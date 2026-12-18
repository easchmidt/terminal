<#
  Terminal's Fear & Greed gauge: seven market-sentiment categories modeled on
  CNN's Fear & Greed Index, scored 0 (extreme fear) to 100 (extreme greed).
  CNN doesn't publish its formulas and blocks automated access to its data, so
  this is Terminal's own reading from public sources, not CNN's number.

  Category                Measure                                         Source
  Market momentum         S&P 500 vs its 125-day average                  FRED SP500
  Stock price strength    52-week highs / (highs + lows), U.S. stocks     Finviz Elite screener
  Stock price breadth     % of U.S. stocks above their 50-day average     Finviz Elite screener
  Put and call options    Total put/call ratio, 5-day average             Cboe daily market statistics
  Market volatility       VIX vs its 50-day average                       FRED VIXCLS
  Safe-haven demand       S&P 500 minus 10-year Treasury, 20-day return   FRED SP500, DGS10
  Junk bond demand        High-yield minus investment-grade spread        FRED BAMLH0A0HYM2, BAMLC0A0CM

  Scoring: momentum, volatility, safe haven, junk bonds and put/call are scored
  by where today's reading ranks among the past year's (252 trading days);
  readings that signal fear (high VIX, wide spreads, many puts) are inverted.
  Strength and breadth are shares already on a 0-100 scale and used as is.
  The overall score is the average of the categories available.

  Dot-sourced by fetch-data.ps1 (uses its Get-Text). Get-Sentiment returns the
  object written to data.js as "sentiment".
#>

function Get-FgRating([double]$s) {
  if ($s -lt 25) { return 'Extreme fear' }
  if ($s -lt 45) { return 'Fear' }
  if ($s -le 55) { return 'Neutral' }
  if ($s -le 75) { return 'Greed' }
  return 'Extreme greed'
}

# Percentile rank (0-100) of the last value among the last $Window values.
function Get-FgRank($Values, [int]$Window = 252) {
  $n = $Values.Count
  if ($n -lt 20) { throw "Only $n readings to rank against" }
  $from = [Math]::Max(0, $n - $Window)
  $x = [double]$Values[$n - 1]; $below = 0; $equal = 0; $count = 0
  for ($i = $from; $i -lt $n; $i++) {
    $v = [double]$Values[$i]; $count++
    if ($v -lt $x) { $below++ } elseif ($v -eq $x) { $equal++ }
  }
  return 100.0 * ($below + 0.5 * $equal) / $count
}

# Pair two date-keyed daily series on their common dates.
function Join-FgSeries($A, $B) {
  $mapB = @{}
  foreach ($o in $B) { $mapB[[string]$o[0]] = [double]$o[1] }
  $out = New-Object System.Collections.Generic.List[object]
  foreach ($o in $A) { $d = [string]$o[0]; if ($mapB.ContainsKey($d)) { $out.Add([object[]]@($d, [double]$o[1], $mapB[$d])) } }
  return , $out
}

function New-FgCategory([string]$Key, [string]$Name, [double]$Score, [string]$Value, [string]$Detail, [string]$AsOf, $Src) {
  $sc = [Math]::Round([Math]::Max(0, [Math]::Min(100, $Score)))
  return [ordered]@{ key = $Key; name = $Name; score = $sc; rating = (Get-FgRating $sc); value = $Value; detail = $Detail; asOf = $AsOf; src = @($Src) }
}

function Get-FgFinvizCount([string]$Filters, [string]$Token) {
  $csv = (Get-Text "https://elite.finviz.com/export.ashx?v=111&f=$Filters&auth=$Token").TrimStart([char]0xFEFF)
  if ($csv -match '^\s*<') { throw 'Finviz returned a web page instead of CSV' }
  $lines = @($csv -split "`r?`n" | Where-Object { $_.Trim() })
  if (-not $lines.Count -or $lines[0] -notmatch 'Ticker') { throw 'Unexpected Finviz screener export' }
  return $lines.Count - 1
}

function Get-Sentiment($Daily, $Prev, [string]$FinvizToken) {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $fred = { param($id) [ordered]@{ label = $id; url = "https://fred.stlouisfed.org/series/$id" } }
  $cats = [ordered]@{}
  $warn = {
    param($msg)
    if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=sentiment::$msg" } else { Write-Warning "Sentiment: $msg" }
  }

  # 1. Market momentum: S&P 500 vs its 125-day moving average.
  try {
    $sp = $Daily['SP500']
    $m = New-Object System.Collections.Generic.List[double]
    for ($i = 124; $i -lt $sp.Count; $i++) {
      $sum = 0.0; for ($j = $i - 124; $j -le $i; $j++) { $sum += [double]$sp[$j][1] }
      $m.Add([double]$sp[$i][1] / ($sum / 125) - 1)
    }
    $last = $m[$m.Count - 1] * 100
    $cats['momentum'] = New-FgCategory 'momentum' 'Market momentum' (Get-FgRank $m) ('{0:+0.0;-0.0}% vs 125-day avg' -f $last) 'S&P 500 against its 125-day moving average, ranked against the past year' ([string]$sp[$sp.Count - 1][0]) @((& $fred 'SP500'))
  } catch { & $warn "momentum: $($_.Exception.Message)" }

  # 2. Market volatility: VIX vs its 50-day moving average (high = fear).
  try {
    $vx = $Daily['VIXCLS']
    $m = New-Object System.Collections.Generic.List[double]
    for ($i = 49; $i -lt $vx.Count; $i++) {
      $sum = 0.0; for ($j = $i - 49; $j -le $i; $j++) { $sum += [double]$vx[$j][1] }
      $m.Add([double]$vx[$i][1] / ($sum / 50) - 1)
    }
    $lastV = [double]$vx[$vx.Count - 1][1]
    $cats['volatility'] = New-FgCategory 'volatility' 'Market volatility' (100 - (Get-FgRank $m)) ('VIX {0:0.0}, {1:+0;-0}% vs 50-day avg' -f $lastV, ($m[$m.Count - 1] * 100)) 'VIX against its 50-day moving average, ranked against the past year; higher volatility scores as fear' ([string]$vx[$vx.Count - 1][0]) @((& $fred 'VIXCLS'))
  } catch { & $warn "volatility: $($_.Exception.Message)" }

  # 3. Safe-haven demand: 20-day S&P 500 return minus the 10-year Treasury's.
  # The Treasury return is approximated from its yield: price change of about
  # -8 x the yield change (duration ~8), plus 20 trading days of interest.
  try {
    $j2 = Join-FgSeries $Daily['SP500'] $Daily['DGS10']
    $m = New-Object System.Collections.Generic.List[double]
    for ($i = 20; $i -lt $j2.Count; $i++) {
      $sRet = $j2[$i][1] / $j2[$i - 20][1] - 1
      $bRet = -8 * ($j2[$i][2] - $j2[$i - 20][2]) / 100 + $j2[$i - 20][2] / 100 * 20 / 252
      $m.Add(($sRet - $bRet) * 100)
    }
    $cats['safehaven'] = New-FgCategory 'safehaven' 'Safe-haven demand' (Get-FgRank $m) ('Stocks {0:+0.0;-0.0} pts vs Treasuries, 20 days' -f $m[$m.Count - 1]) '20-day S&P 500 return minus the 10-year Treasury return, ranked against the past year' ([string]$j2[$j2.Count - 1][0]) @((& $fred 'SP500'), (& $fred 'DGS10'))
  } catch { & $warn "safe haven: $($_.Exception.Message)" }

  # 4. Junk bond demand: high-yield minus investment-grade spread (wide = fear).
  try {
    $j2 = Join-FgSeries $Daily['BAMLH0A0HYM2'] $Daily['BAMLC0A0CM']
    $m = New-Object System.Collections.Generic.List[double]
    foreach ($o in $j2) { $m.Add($o[1] - $o[2]) }
    $cats['junk'] = New-FgCategory 'junk' 'Junk bond demand' (100 - (Get-FgRank $m)) ('{0:0.00} pts junk over investment grade' -f $m[$m.Count - 1]) 'High-yield minus investment-grade bond spread, ranked against the past year; a wider gap scores as fear' ([string]$j2[$j2.Count - 1][0]) @((& $fred 'BAMLH0A0HYM2'), (& $fred 'BAMLC0A0CM'))
  } catch { & $warn "junk bonds: $($_.Exception.Message)" }

  # 5. Put and call options: total put/call ratio from Cboe's daily market
  # statistics, kept in data.js so each run fetches only the days it lacks
  # (the first run backfills about a year).
  $pc = [ordered]@{}
  if ($Prev -and $Prev.putCall) { foreach ($o in $Prev.putCall) { $pc[[string]$o[0]] = [double]$o[1] } }
  try {
    $today = (Get-Date).ToUniversalTime().Date
    $backDays = if ($pc.Count -ge 200) { 14 } else { 380 }
    $got = 0; $miss = 0
    for ($k = $backDays; $k -ge 0; $k--) {
      $d = $today.AddDays(-$k)
      if ($d.DayOfWeek -eq 'Saturday' -or $d.DayOfWeek -eq 'Sunday') { continue }
      $ds = $d.ToString('yyyy-MM-dd')
      if ($pc.Contains($ds)) { continue }
      try {
        $j = (Get-Text "https://cdn.cboe.com/data/us/options/market_statistics/daily/${ds}_daily_options") | ConvertFrom-Json
        $r = @($j.ratios | Where-Object { $_.name -eq 'TOTAL PUT/CALL RATIO' })[0]
        $v = 0.0
        if ($r -and [double]::TryParse([string]$r.value, [Globalization.NumberStyles]::Float, $inv, [ref]$v)) { $pc[$ds] = $v; $got++ }
      } catch { $miss++ }   # holidays and days not published yet
    }
    Write-Host "Cboe put/call: $got new days ($miss unavailable), $($pc.Count) on file"
    $keys = @($pc.Keys | Sort-Object)
    $sorted = [ordered]@{}; foreach ($k2 in $keys) { $sorted[$k2] = $pc[$k2] }
    $pc = $sorted
    $vals = @($pc.Values)
    $m = New-Object System.Collections.Generic.List[double]
    for ($i = 4; $i -lt $vals.Count; $i++) { $m.Add(($vals[$i] + $vals[$i - 1] + $vals[$i - 2] + $vals[$i - 3] + $vals[$i - 4]) / 5) }
    $cats['putcall'] = New-FgCategory 'putcall' 'Put and call options' (100 - (Get-FgRank $m)) ('Put/call {0:0.00} (5-day avg)' -f $m[$m.Count - 1]) 'Cboe total put/call ratio, 5-day average, ranked against the past year; more puts scores as fear' ($keys[$keys.Count - 1]) @([ordered]@{ label = 'Cboe daily statistics'; url = 'https://www.cboe.com/us/options/market_statistics/daily/' })
  } catch { & $warn "put/call: $($_.Exception.Message)" }

  # 6-7. Stock price strength and breadth: Finviz Elite screener counts.
  if ($FinvizToken) {
    $screen = 'https://finviz.com/screener.ashx?v=111&f='
    try {
      $hi = Get-FgFinvizCount 'ind_stocksonly,ta_highlow52w_nh' $FinvizToken
      $lo = Get-FgFinvizCount 'ind_stocksonly,ta_highlow52w_nl' $FinvizToken
      $sc = if ($hi + $lo) { 100.0 * $hi / ($hi + $lo) } else { 50 }
      $cats['strength'] = New-FgCategory 'strength' 'Stock price strength' $sc ("$hi new 52-week highs, $lo lows") 'Stocks at 52-week highs as a share of those at highs or lows' $today.ToString('yyyy-MM-dd') @(
        [ordered]@{ label = 'Finviz new highs'; url = "${screen}ind_stocksonly,ta_highlow52w_nh" },
        [ordered]@{ label = 'Finviz new lows'; url = "${screen}ind_stocksonly,ta_highlow52w_nl" })
    } catch { & $warn "strength: $($_.Exception.Message)" }
    try {
      $above = Get-FgFinvizCount 'ind_stocksonly,ta_sma50_pa' $FinvizToken
      $below = Get-FgFinvizCount 'ind_stocksonly,ta_sma50_pb' $FinvizToken
      if (-not ($above + $below)) { throw 'No stocks counted' }
      $sc = 100.0 * $above / ($above + $below)
      $cats['breadth'] = New-FgCategory 'breadth' 'Stock price breadth' $sc ('{0:0}% of stocks above 50-day avg' -f $sc) 'Share of U.S. stocks trading above their 50-day moving average' $today.ToString('yyyy-MM-dd') @(
        [ordered]@{ label = 'Finviz above 50-day'; url = "${screen}ind_stocksonly,ta_sma50_pa" })
    } catch { & $warn "breadth: $($_.Exception.Message)" }
  }

  # Keep the last good reading for any category that failed this run.
  $order = 'momentum', 'strength', 'breadth', 'putcall', 'volatility', 'safehaven', 'junk'
  $list = New-Object System.Collections.Generic.List[object]
  foreach ($k in $order) {
    if ($cats.Contains($k)) { $list.Add($cats[$k]); continue }
    $old = if ($Prev -and $Prev.categories) { @($Prev.categories | Where-Object { $_.key -eq $k })[0] } else { $null }
    if ($old) { $old | Add-Member -NotePropertyName stale -NotePropertyValue $true -Force; $list.Add($old) }
  }
  if ($list.Count -lt 3) { throw "Only $($list.Count) sentiment categories available" }

  $sum = 0.0; foreach ($c in $list) { $sum += [double]$c.score }
  $score = [Math]::Round($sum / $list.Count)
  $asOf = if ($cats.Contains('momentum')) { $cats['momentum'].asOf } else { (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd') }

  # Overall-score history, one point per market day, for the 1-week/1-month/1-year comparisons.
  $hist = [ordered]@{}
  if ($Prev -and $Prev.history) { foreach ($o in $Prev.history) { $hist[[string]$o[0]] = [double]$o[1] } }
  $hist[$asOf] = $score
  $histList = New-Object System.Collections.Generic.List[object]
  foreach ($k in @($hist.Keys | Sort-Object | Select-Object -Last 400)) { $histList.Add([object[]]@($k, [double]$hist[$k])) }
  $pcList = New-Object System.Collections.Generic.List[object]
  foreach ($k in @($pc.Keys | Select-Object -Last 300)) { $pcList.Add([object[]]@($k, [double]$pc[$k])) }

  Write-Host "Fear & Greed: $score ($(Get-FgRating $score)) from $($list.Count) categories"
  return [ordered]@{
    asOf = $asOf; score = $score; rating = (Get-FgRating $score)
    categories = $list; history = $histList; putCall = $pcList
  }
}
