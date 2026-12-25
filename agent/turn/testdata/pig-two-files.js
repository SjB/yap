const [a, b] = await Promise.all([tools.read({ path: "a.txt" }), tools.read({ path: "b.txt" })]);
const count = (s) => s.trim().split("\n").length;
console.log("reading both files in one script");
return { a: count(a), b: count(b), total: count(a) + count(b) };
