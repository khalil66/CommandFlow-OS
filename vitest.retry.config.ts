// Standalone test configuration: never loads the application's build/deploy plugins.
export default {
  resolve: { alias: { "@": new URL("./src", import.meta.url).pathname } },
  test: { environment: "node", maxWorkers: 2 },
};
