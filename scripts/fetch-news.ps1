<#
  Writes data/news.js (window.TERMINAL_NEWS) from the Finviz Elite news export:
  market news (v=1) and stock news with tickers (v=3), last 48 hours, newest
  first. Needs FINVIZ_API_TOKEN. If every download fails, the existing file is
  left as it is. Run by .github/workflows/deploy.yml and scripts/watch-news.ps1.
#>
[CmdletBinding()]
param([string]$OutFile)
$ErrorActionPreference = 'Stop'
if (-not $OutFile) { $OutFile = Join-Path $PSScriptRoot '..\data\news.js' }
$inv = [Globalization.CultureInfo]::InvariantCulture
$CurlExe = if ($env:OS -eq 'Windows_NT') { 'curl.exe' } else { 'curl' }

function Get-Text([string]$Url) {
  $f = [IO.Path]::GetTempFileName()
  try {
    $code = & $CurlExe -sSL --http1.1 --connect-timeout 20 --max-time 60 --retry 2 --retry-delay 5 --retry-all-errors `
      -A 'Mozilla/5.0 (compatible; terminal/1.0)' -o $f -w '%{http_code}' $Url
    if ($LASTEXITCODE -ne 0 -or $code -ne '200') {
      $safe = $Url -replace '(api_key|auth)=[^&]+', '$1=***'   # never print the token
      throw "Download failed: HTTP $code (curl exit $LASTEXITCODE) for $safe"
    }
    return [IO.File]::ReadAllText($f)
  } finally { Remove-Item $f -ErrorAction SilentlyContinue }
}

function Get-Eastern {
  foreach ($tzId in 'America/New_York', 'Eastern Standard Time') {
    try { return [TimeZoneInfo]::FindSystemTimeZoneById($tzId) } catch { }
  }
  throw 'Eastern time zone not found'
}

# First column whose name matches one of the patterns (the export's exact
# headers aren't documented, so accept the likely spellings).
function Find-Column($Names, [string[]]$Patterns) {
  foreach ($p in $Patterns) { foreach ($n in $Names) { if ($n -match $p) { return $n } } }
  return $null
}

function Write-Warn([string]$Msg) {
  if ($env:GITHUB_ACTIONS) { Write-Host "::warning title=finviz-news::$Msg" } else { Write-Warning $Msg }
}

$token = $env:FINVIZ_API_TOKEN
if (-not $token) { Write-Warn 'FINVIZ_API_TOKEN is not set; news left as it is.'; return }

$et = Get-Eastern
$cutoff = [DateTime]::UtcNow.AddHours(-48)
$formats = [string[]]@('yyyy-MM-dd HH:mm:ss', 'yyyy-MM-dd HH:mm', 'MM/dd/yyyy HH:mm:ss', 'MM/dd/yyyy hh:mm:ss tt', 'MM/dd/yyyy hh:mm tt', 'MM/dd/yyyy HH:mm', 'yyyy-MM-ddTHH:mm:ss')
$items = New-Object System.Collections.Generic.List[object]
$seen = @{}
$columns = [ordered]@{}
$ok = 0

foreach ($feed in @(@{ v = 1; kind = 'market' }, @{ v = 3; kind = 'stock' })) {
  try {
    $csv = (Get-Text "https://elite.finviz.com/news_export.ashx?v=$($feed.v)&auth=$token").TrimStart([char]0xFEFF)
    if ($csv -match '^\s*<') { throw 'Got a web page instead of CSV (check the token)' }
    $rows = @($csv | ConvertFrom-Csv)
    if (-not $rows.Count) { throw 'Empty export' }
    $names = @($rows[0].PSObject.Properties.Name)
    $columns[$feed.kind] = $names -join ','
    $cTitle = Find-Column $names '^title$', '^headline$', 'title'
    $cUrl = Find-Column $names '^url$', '^link$', 'url', 'link'
    $cSource = Find-Column $names '^source$', 'source', 'publisher'
    $cDate = Find-Column $names '^date$', '^datetime$', 'date', 'time'
    $cTicker = Find-Column $names '^ticker$', '^tickers$', 'ticker', 'symbol'
    $cCat = Find-Column $names '^category$', 'category', 'type'
    if (-not $cTitle -or -not $cUrl) { throw "Unrecognized columns: $($names -join ', ')" }
    $ok++
    foreach ($r in $rows) {
      $url = [string]$r.$cUrl; $title = ([string]$r.$cTitle).Trim()
      if (-not $url -or -not $title) { continue }
      $tickers = @()
      if ($cTicker) { $tickers = @(([string]$r.$cTicker) -split '[,\s]+' | Where-Object { $_ -match '^[A-Z][A-Z0-9.\-]{0,9}$' }) }
      if ($seen.ContainsKey($url)) {
        # Same story in both feeds: keep the stock feed's tickers.
        $prev = $seen[$url]; $prev.tickers = @(@($prev.tickers) + $tickers | Select-Object -Unique); continue
      }
      $when = $null
      if ($cDate) {
        $d = [datetime]::MinValue
        if ([datetime]::TryParseExact(([string]$r.$cDate).Trim(), $formats, $inv, [Globalization.DateTimeStyles]::None, [ref]$d)) {
          $when = [TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($d, 'Unspecified'), $et)
        }
      }
      if ($when -and $when -lt $cutoff) { continue }
      $item = [pscustomobject][ordered]@{
          id = $url
          title = $title
          source = if ($cSource) { ([string]$r.$cSource).Trim() } else { '' }
          time = if ($when) { $when.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv) } else { $null }
          url = $url
          tickers = $tickers
          category = if ($cCat) { ([string]$r.$cCat).Trim() } else { '' }
          kind = $feed.kind
        }
      $seen[$url] = $item
      $items.Add($item)
    }
    Write-Host "Finviz $($feed.kind) news: $($rows.Count) rows"
  } catch { Write-Warn "Finviz $($feed.kind) news: $($_.Exception.Message)" }
}

if ($ok -eq 0) { Write-Warn 'No news feed could be read; news left as it is.'; return }

$sorted = @($items | Sort-Object @{ Expression = { if ($_.time) { $_.time } else { '' } }; Descending = $true } | Select-Object -First 400)
$payload = [ordered]@{
  generated = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
  columns = $columns
  items = $sorted
}
$json = $payload | ConvertTo-Json -Depth 5 -Compress
$dir = Split-Path $OutFile
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
[IO.File]::WriteAllText($OutFile, "window.TERMINAL_NEWS = $json;`n", (New-Object Text.UTF8Encoding($false)))
Write-Host "Wrote $OutFile ($($sorted.Count) items)"
