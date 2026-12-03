import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  plugins: [react()],
  // IPv4 loopback, so both http://localhost:5173 and http://127.0.0.1:5173 open. Left to its
  // default the server takes "localhost", which Node resolves to ::1 alone.
  server: { host: "127.0.0.1", port: 5173, strictPort: true },
  // Two pages: the app at the root, and the test console at /console.html.
  build: { rolldownOptions: { input: { app: "index.html", console: "console.html" } } },
});
