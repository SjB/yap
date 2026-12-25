// Install per-script state and return a host-only function for committing it.
(function (snapshot) {
  const parse = JSON.parse, stringify = JSON.stringify;
  const bind = Function.prototype.call.bind(Function.prototype.bind);
  const call = Function.prototype.call;
  const get = bind(call, Map.prototype.get);
  const set = bind(call, Map.prototype.set);
  const remove = bind(call, Map.prototype.delete);
  const each = bind(call, Map.prototype.forEach);
  const TypeErr = TypeError, RangeErr = RangeError;
  const state = new Map();
  let chars = 0, dirty = false;
  const valueLimit = 262144, totalLimit = 1048576;
  for (const [id, json] of parse(snapshot)) {
    const key = typeof id === "string" ? parse(id) : undefined;
    if (typeof key !== "string" || typeof json !== "string" || json.length > valueLimit || get(state, id) !== undefined)
      throw new TypeErr("invalid Code Mode state snapshot");
    parse(json);
    chars += key.length + json.length;
    if (chars > totalLimit) throw new RangeErr("Code Mode state snapshot is too large");
    set(state, id, json);
  }
  function checkKey(name, key) {
    if (typeof key !== "string") throw new TypeErr(name + "() key must be a string");
  }
  function store(key, value) {
    checkKey("store", key);
    // Serialization can run user code (toJSON), so read the old value after it.
    let json;
    if (value !== undefined) {
      try { json = stringify(value); }
      catch { throw new TypeErr("store() value is not JSON-serializable"); }
      if (json === undefined) throw new TypeErr("store() value is not JSON-serializable");
      if (json.length > valueLimit) throw new RangeErr("store() value exceeds 262144 characters of JSON");
    }
    // Keep the quoted key so Goja's JSON.parse replacement of lone
    // surrogates cannot change a key or collapse two keys on resume.
    const id = stringify(key);
    const old = get(state, id);
    if (old === json) return;
    const next = chars - (old === undefined ? 0 : key.length + old.length)
      + (json === undefined ? 0 : key.length + json.length);
    if (next > totalLimit) throw new RangeErr("store() exceeds 1048576 total characters of JSON and keys");
    if (json === undefined) remove(state, id);
    else set(state, id, json);
    chars = next;
    dirty = true;
  }
  function load(key) {
    checkKey("load", key);
    const json = get(state, stringify(key));
    return json === undefined ? undefined : parse(json);
  }
  Object.defineProperty(globalThis, "store", { value: store, enumerable: true });
  Object.defineProperty(globalThis, "load", { value: load, enumerable: true });
  return () => {
    if (!dirty) return undefined;
    // Serialize only primitives; script changes to Array.prototype.toJSON
    // must not affect the persisted snapshot.
    let result = "[", comma = "";
    each(state, (json, key) => {
      result += comma + "[" + stringify(key) + "," + stringify(json) + "]";
      comma = ",";
    });
    return result + "]";
  };
})
