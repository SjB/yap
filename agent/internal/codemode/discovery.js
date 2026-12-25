// The catalog and all methods come from the same authorized snapshot.
// Aliases point to closures bound to the original Yap registry key.
((tools, catalogJSON) => {
  const catalog = JSON.parse(catalogJSON) || [];
  const namespaces = new Map();
  const usedNames = new Set();
  const methods = new Map();
  const has = (obj, key) => Object.prototype.hasOwnProperty.call(obj, key);
  const identifier = (s) => s.replace(/[^a-zA-Z0-9_$]/g, "_").replace(/^(?=[0-9]|$)/, "_");
  const loose = (s) => identifier(s.trim().replace(/[./]/g, "__")).toLowerCase().replace(/^mcp__/, "");
  const comparable = (s) => s.toLowerCase().replace(/[^a-z0-9]/g, "");

  for (const tool of catalog) {
    const fn = tools[tool.name];
    const alias = tool.identifier;
    // An alias must not shadow an exact registry key or an earlier alias.
    if (!has(tools, alias)) tools[alias] = fn;
    tool.id = tools[alias] === fn && !usedNames.has(alias) ? alias : tool.name;
    usedNames.add(tool.id);
    methods.set(tool.id, fn);
    if (tool.namespace) {
      if (!namespaces.has(tool.namespace)) namespaces.set(tool.namespace, []);
      namespaces.get(tool.namespace).push(tool);
    }
  }
  const nsName = (s) => "mcp__" + identifier(s);
  const findNamespace = (name) => [...namespaces.keys()].find(
    (ns) => loose(ns) === loose(name) || loose(nsName(ns)) === loose(name));
  const paramName = (name) => identifier(name) === name ? name : JSON.stringify(name);
  const signature = (tool) => `${paramName(tool.id)}(args: ${tool.arguments}): Promise<${tool.result}>;`;
  const sample = (tool) => `${tool.description}\n\ncodemode tool declaration:\n\`\`\`ts\ndeclare const tools: { ${signature(tool)} };\n\`\`\``;
  const all = Object.freeze(catalog.map((tool) => Object.freeze({ name: tool.id, description: tool.description })));

  function guard(target, label, names, fallback) {
    return new Proxy(Object.freeze(target), {
      get(object, prop, receiver) {
        if (typeof prop !== "string" || prop in object || prop === "then" || prop === "toJSON") {
          return Reflect.get(object, prop, receiver);
        }
        const wanted = comparable(prop);
        const exact = names.filter((name) => comparable(name) === wanted);
        if (exact.length === 1) return object[exact[0]];
        const nested = fallback(prop);
        if (nested !== undefined) return nested;
        const close = exact.length ? exact : names.filter((name) => wanted && comparable(name).includes(wanted));
        const hint = close.length ? ` Did you mean ${close.slice(0, 5).map((name) => `${label}.${name}`).join(", ")}?` : "";
        throw new TypeError(`${label}.${prop} does not exist.${hint} Use ALL_TOOLS to list tools or check with "${prop}" in ${label}.`);
      },
    });
  }
  const segments = (name) => name.split("__").map(comparable);
  function namespace(prefix) {
    const start = segments(prefix);
    const members = Object.create(null);
    for (const [name, fn] of methods) {
      const parts = segments(name);
      if (parts.length <= start.length || !start.every((part, i) => part === parts[i])) continue;
      const key = name.split("__").slice(start.length).join("__");
      if (!has(members, key)) members[key] = fn;
    }
    const keys = Object.keys(members);
    if (!keys.length) return undefined;
    return guard(members, `tools.${prefix}`, keys, (p) => namespace(`${prefix}__${p}`));
  }

  // BM25 over the allowed catalog only, with deterministic ties in registry
  // order. Namespace words don't help distinguish tools inside one server.
  const words = (s) => s.replace(/([a-z0-9])([A-Z])/g, "$1 $2").toLowerCase().match(/[a-z0-9]+/g) || [];
  function rank(query, limit, ns) {
    const terms = [...new Set(words(query))];
    const pool = ns ? (namespaces.get(findNamespace(ns)) || []) : catalog;
    if (!terms.length || !pool.length) return [];
    const docs = pool.map((t) => {
      const tokens = words(`${t.id} ${t.description} ${t.arguments} ${ns ? "" : t.namespace || ""}`);
      const freq = new Map();
      for (const word of tokens) freq.set(word, (freq.get(word) || 0) + 1);
      return { t, length: tokens.length, freq, score: 0 };
    });
    const avg = docs.reduce((sum, doc) => sum + doc.length, 0) / docs.length || 1;
    for (const term of terms) {
      const df = docs.filter((doc) => doc.freq.has(term)).length;
      const idf = Math.log(1 + (docs.length - df + 0.5) / (df + 0.5));
      for (const doc of docs) {
        const tf = doc.freq.get(term) || 0;
        doc.score += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * doc.length / avg));
      }
    }
    return docs.filter((doc) => doc.score > 0).sort((a, b) => b.score - a.score).slice(0, limit).map((doc) => doc.t);
  }
  async function searchTools(query, options) {
    if (typeof query !== "string") throw new TypeError("searchTools() expects a query string");
    const limit = options?.limit ?? 8;
    const ns = options?.namespace;
    if (!Number.isInteger(limit) || limit <= 0) throw new TypeError("searchTools() limit must be a positive integer");
    if (ns != null && typeof ns !== "string") throw new TypeError("searchTools() namespace must be a string");
    return rank(query, limit, ns).map((t) => ({ name: t.id, description: sample(t) }));
  }
  async function describeTool(name) {
    if (typeof name !== "string") throw new TypeError("describeTool() expects a tool name");
    const tool = catalog.find((t) => t.name === name || t.id === name);
    return tool && sample(tool);
  }
  async function describeNamespace(name) {
    if (typeof name !== "string") throw new TypeError("describeNamespace() expects a namespace name");
    const ns = findNamespace(name);
    if (ns !== undefined) return { name: nsName(ns), tools: namespaces.get(ns).map((t) => t.id) };
  }
  const comment = (s) => "// " + s.replace(/[\r\n]+/g, " ");
  const line = (t, limit) => `${comment(t.description.length <= limit ? t.description : t.description.slice(0, limit) + "…")}\n${signature(t)}`;
  function namespaceView(ns) {
    const list = namespaces.get(ns);
    const full = list.map((t) => line(t, 120)).join("\n");
    return `${comment(nsName(ns))}\n${full.length <= 6000 ? full : list.map((t) => t.id).join("\n")}`;
  }
  function searchView(query, ns, limit = 6) {
    const matches = rank(query, limit, ns);
    return matches.length ? matches.map((t, i) => i < 2 ? line(t, 600) : comment(`${t.id}: ${t.description.slice(0, 120)}`)).join("\n") : "// No matching tools found.";
  }
  async function api(...args) {
    return args.flat().map((arg) => {
      if (typeof arg === "string") {
        const ns = findNamespace(arg);
        if (ns !== undefined) return namespaceView(ns);
        const wanted = loose(arg);
        const exact = catalog.find((t) => arg === t.name || wanted === loose(t.id));
        if (exact) return line(exact, Infinity);
        const local = catalog.filter((t) => t.namespace && wanted === loose(t.id.split("__").slice(2).join("__"))).slice(0, 5);
        return local.length ? local.map((t) => line(t, Infinity)).join("\n") : searchView(arg);
      }
      if (arg && typeof arg.query === "string" && arg.query.trim()) {
        return searchView(arg.query, arg.namespace, arg.limit > 0 ? Math.ceil(arg.limit) : 6);
      }
      if (arg && typeof arg.namespace === "string") {
        const ns = findNamespace(arg.namespace);
        return ns !== undefined ? namespaceView(ns) : "// No matching namespace found.";
      }
      return "// api() takes tool or namespace names, { query, namespace?, limit? }, or { namespace }.";
    }).join("\n\n");
  }
  for (const [name, value] of Object.entries({
    tools: guard(tools, "tools", [...methods.keys()], namespace), ALL_TOOLS: all,
    searchTools, describeTool, describeNamespace, api,
  })) Object.defineProperty(globalThis, name, { value, enumerable: true });
})
