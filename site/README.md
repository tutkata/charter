# Charter landing page

One page: what Charter is, how the hook and the vault divide the work, a simulation that
compares curators under different charters, and the roadmap. The simulation (`sim.js`) is
a simplified model of the vault's no-swap rebalance and of the epoch close. It is an
illustration: not contract output, and not a forecast.

- `template.html` — the page, with a marker where the simulation goes.
- `sim.js` — the simulation.
- `build.py` — joins the two. Writes `charter-finance.html` (the page body, as published)
  and `preview/index.html` (the same page as a complete document).
- `calib.js`, `palette.js` — checks run while the page was made: the simulation's
  figures, and the chart colours' separation and contrast.

```sh
python3 site/build.py
open site/preview/index.html
```
