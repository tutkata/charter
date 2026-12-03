import { StrictMode } from "react";
import { createRoot } from "react-dom/client";

import { App } from "./app";
import { ChainProvider } from "./state/chain-provider";

import "./styles/tokens.css";
import "./styles/app.css";

const root = document.getElementById("root");
if (!root) throw new Error("index.html has no #root element.");

createRoot(root).render(
  <StrictMode>
    <ChainProvider>
      <App />
    </ChainProvider>
  </StrictMode>,
);
