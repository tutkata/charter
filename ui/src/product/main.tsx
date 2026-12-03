import { StrictMode } from "react";
import { createRoot } from "react-dom/client";

import { ChainProvider } from "../state/chain-provider";

import { App } from "./app";

// The brand tokens stand in for the console's, so the views the two pages share are styled once.
import "./styles/tokens.css";
import "../styles/app.css";
import "./styles/product.css";

const root = document.getElementById("root");
if (!root) throw new Error("index.html has no #root element.");

createRoot(root).render(
  <StrictMode>
    <ChainProvider>
      <App />
    </ChainProvider>
  </StrictMode>,
);
