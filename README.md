# Terminal

A personal markets and macro terminal: a static site of the data points worth watching, refreshed
from public sources as new numbers come out. It started as a copy of Fed Watch
(https://easchmidt.github.io/warshwatch/) and keeps that site's Fed focus as its first module.

## Modules

Sections belong to modules (`MODULES` and `SECTIONS` in `assets/app.js`). Fed-focus items, the
indicators Fed Chair Kevin Warsh named in his
[Aug 28, 2026 Jackson Hole speech](https://www.federalreserve.gov/newsevents/speech/warsh20260828a.htm)
and his April 2026 confirmation hearing, carry a violet `FED` tag and rule so they stay identifiable as
other modules are added. [METRICS.md](METRICS.md) lists each Fed metric and its data source.

- **FED: Fed Watch.** Inflation, demand, labor, financial conditions, money.
- **Fear & Greed.** Terminal's own market-sentiment gauge, modeled on CNN's Fear & Greed Index (CNN's data
  feed blocks automated access, and CNN doesn't publish its formulas, so the numbers won't match CNN's
  exactly). Seven categories, each scored 0 (extreme fear) to 100 (extreme greed), and an overall score that
  is their average. `scripts/sentiment.ps1` computes them; the header of that file lists each measure.
  Momentum, volatility, safe-haven demand, junk-bond demand (FRED) and put/call (Cboe) are ranked against
  the past year; stock price strength and breadth (Finviz Elite screener counts) are shares used as is. A
  category that fails keeps its last reading, marked with its date. The overall score's history builds up
  in `data.js` for the previous-close, 1-week, 1-month and 1-year comparisons.
- Not Fed-focus items (no tag): Fear & Greed, 30-year mortgage rate, recent high-impact readings, release calendar.

To add a module: add an entry to `MODULES`, add its sections with `module: '<id>'`, add any new FRED
series to the `$fred` map in `scripts/fetch-data.ps1`, and add a link to the module nav in `index.html`.

Readings with a benchmark (inflation against the 2% target, breadth against its 2000–19 average) get an
off-target callout: green within the near band, amber beyond it, red past the far band (`goal` on a panel).

## How it works

- `scripts/fetch-data.ps1` downloads the data and writes `data/data.js`. Sources:
  - About 30 FRED series
  - Cleveland Fed median PCE
  - BEA's detailed PCE price table, used to compute the "breadth" metric: the share of PCE components with inflation above 3%
  - FRED's release calendar, for the "Upcoming data releases" table and each chart's next-update date (needs the API key; a local run without one keeps the calendar already in `data.js`)
  - The Finviz Elite economic calendar export, for the "Recent high-impact readings" table (actual, expected and prior values). Needs a Finviz Elite API token; without one the readings already in `data.js` are kept, and the table stays hidden if there are none
  - For the Fear & Greed gauge: FRED daily series (SP500, VIXCLS, DGS10, BAMLH0A0HYM2, BAMLC0A0CM), Cboe's daily options statistics (total put/call ratio; the first run backfills a year, about 2 minutes) and Finviz Elite screener counts (52-week highs and lows, stocks above their 50-day average)
- `.github/workflows/deploy.yml` runs that script every day at 14:15 UTC (9:15 AM ET in winter,
  10:15 AM in summer; GitHub can start scheduled runs late), on every push to `main` and on
  demand. It then publishes the site to GitHub Pages. Each run starts from the data the live
  site is serving, so if a download fails, the live data stays as it is. The daily run publishes
  only when the data changed.
- `.github/workflows/watch.yml` runs `scripts/watch-releases.ps1` on weekdays. GitHub starts
  scheduled runs hours late, so instead of timing the refresh, the watcher stays running through
  the release window (8:20 AM-6:30 PM ET). Every 2 minutes it checks whether a release due today
  (from the site's own release calendar, plus today's high-impact Finviz releases) is out but not
  yet on the site, and if so starts the refresh workflow. New numbers usually appear within about
  10 minutes. It has several start times so that one of them begins before the morning releases,
  exits once everything due today is live, and the daily run above stays as a backup. It uses the
  same secrets; no extra setup is needed.

## Run locally (Windows)

```powershell
powershell -ExecutionPolicy Bypass -File scripts/fetch-data.ps1   # refresh data
powershell -ExecutionPolicy Bypass -File scripts/serve.ps1        # http://localhost:8080
```

## Deploy to GitHub Pages

1. Create a new empty repository on GitHub.
2. Push this folder to its `main` branch.
3. In the repository, go to **Settings → Pages → Build and deployment → Source** and choose **GitHub Actions**.
4. Get a free FRED API key at https://fred.stlouisfed.org/docs/api/api_key.html. Add it under
   **Settings → Secrets and variables → Actions → New repository secret**, named `FRED_API_KEY`.
   FRED's public CSV endpoint stalls requests from GitHub's servers, so the scheduled refresh needs the key.
   Without it, the workflow redeploys the committed `data/data.js` unchanged.
5. Optional: for the high-impact readings table, add your Finviz Elite API token (shown at
   https://elite.finviz.com/apis/calendar/economic) as a second secret named `FINVIZ_API_TOKEN`.
6. The workflow runs on the push. The site appears at `https://<user>.github.io/terminal/`.

GitHub turns off scheduled workflows after 60 days with no repository activity. If the data
stops updating, re-enable the workflow from the Actions tab.
