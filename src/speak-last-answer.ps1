# Claude Code Stop hook: reads Claude's last answer aloud (code blocks skipped).
# Online voice via edge-tts, automatic fallback to an offline Windows (SAPI) voice.
#
# Modes:
#   (default)  hook mode - reads the Stop hook JSON from stdin, remembers the text and
#              speaks it in the background (unless read-aloud is off)
#   -Stop      silences a running speech (UserPromptSubmit hook and the stop hotkey)
#   -Replay    reads the last answer again, also while read-aloud is off (replay hotkey)
#   -Toggle    turns read-aloud on or off and says which (on/off hotkey)
#   -DryRun    hook mode, but prints the text instead of speaking (for testing)
#   -Worker    internal - speaks the given text file, then deletes it
#
# Voices: tts\voice.json next to the hooks folder (written by the installer), e.g.
#   { "engine": "edge", "edgeVoice": "en-US-AriaNeural", "edgeRate": "+0%",
#     "voices": { "de": "de-DE-SeraphinaMultilingualNeural", "pl": "pl-PL-ZofiaNeural" },
#     "sapiVoice": "Microsoft Zira Desktop", "sapiRate": 1 }
# edgeVoice is the main voice. Each paragraph is checked for its language; a paragraph in
# a language listed under "voices" is read with that voice.
# Off switch: the file <claude dir>\tts-off (-Toggle creates and deletes it).
param(
    [switch]$Stop,
    [switch]$Replay,
    [switch]$Toggle,
    [switch]$DryRun,
    [switch]$Worker,
    [string]$TextFile
)

$ClaudeDir  = Split-Path -Parent $PSScriptRoot   # this script lives in <claude dir>\hooks
$TtsDir     = Join-Path $ClaudeDir 'tts'

$Engine    = 'edge'                       # 'edge' (natural, online) or 'sapi' (offline only)
$EdgeVoice = 'en-US-AriaNeural'
$EdgeRate  = '+0%'                        # e.g. '+10%' faster, '-10%' slower
$Voices    = [ordered]@{}                 # language -> edge voice for paragraphs in other languages
$VoiceName = 'Microsoft Zira Desktop'     # SAPI voice, also the fallback when edge fails
$Rate      = 1      # SAPI speed: -10 (slow) .. 10 (fast)
$MaxChars  = 3000   # safety cap for what gets spoken (~3 minutes)
$FirstChunkChars = 200   # small first chunk so speech starts quickly
$ChunkChars      = 450
$SynthTimeoutMs  = 10000

$configFile = Join-Path $TtsDir 'voice.json'
if (Test-Path $configFile) {
    try {
        $config = [IO.File]::ReadAllText($configFile) | ConvertFrom-Json
        if ($config.engine)    { $Engine    = $config.engine }
        if ($config.edgeVoice) { $EdgeVoice = $config.edgeVoice }
        if ($config.edgeRate)  { $EdgeRate  = $config.edgeRate }
        if ($config.sapiVoice) { $VoiceName = $config.sapiVoice }
        if ($null -ne $config.sapiRate) { $Rate = [int]$config.sapiRate }
        if ($config.voices) {
            foreach ($entry in $config.voices.PSObject.Properties) {
                if ($entry.Value) { $Voices[$entry.Name.ToLower()] = [string]$entry.Value }
            }
        }
    } catch { }
}
$DefaultLanguage = ($EdgeVoice -split '-')[0].ToLower()
$Voices[$DefaultLanguage] = $EdgeVoice    # the main voice always reads its own language

$StateDir   = Join-Path $env:TEMP 'claude-tts'
$PidFile    = Join-Path $StateDir 'speaker.pid'
$LogFile    = Join-Path $StateDir 'speak.log'
$LastFile   = Join-Path $StateDir 'last.txt'    # spoken text of the last answer, for -Replay
$OffFlag    = Join-Path $ClaudeDir 'tts-off'
$EdgeScript = Join-Path $TtsDir 'edge_say.py'

# short confirmations, spoken offline in the language of the configured voice
# (non-ASCII letters as \u escapes: the installer must stay ASCII-only)
$Announcements = @{
    'de' = @{ on = 'Vorlesen an.'; off = 'Vorlesen aus.'; empty = 'Nichts zum Wiederholen.' }
    'en' = @{ on = 'Read-aloud on.'; off = 'Read-aloud off.'; empty = 'Nothing to repeat.' }
    'pl' = @{ on = [regex]::Unescape('Czytanie w\u0142\u0105czone.'); off = [regex]::Unescape('Czytanie wy\u0142\u0105czone.')
              empty = [regex]::Unescape('Nie ma nic do powt\u00F3rzenia.') }
}

# status symbols read as words, in the language of their paragraph (other emoji are dropped)
$SymbolWords = @{
    'de' = @{ done = 'erledigt'; open = 'offen' }
    'en' = @{ done = 'done'; open = 'open' }
    'pl' = @{ done = 'zrobione'; open = 'otwarte' }
}
$DoneMark = [string][char]1   # placeholders until the paragraph's language is known
$OpenMark = [string][char]2

# language of a paragraph: frequent short words and letters typical of the language
$LanguageHints = @{
    'de' = @{ letters = '[\u00E4\u00F6\u00FC\u00DF]'
              words = 'der|die|das|und|ist|nicht|ein|eine|mit|auf|f\u00FCr|ich|du|wir|sie|es|zu|den|dem|des|von|im|sind|wird|werden|auch|noch|nur|aber|oder|wenn|dass|bei|nach|aus|wie|hat|haben|kann|soll|kein|keine|schon|jetzt|hier|dann' }
    'en' = @{ letters = $null
              words = 'the|and|is|are|not|with|for|you|we|it|of|that|this|be|have|has|can|should|what|which|or|but|if|from|at|by|does|there|they|would|your|just|now|then|here' }
    'pl' = @{ letters = '[\u0105\u0107\u0119\u0142\u0144\u015B\u017A\u017C]'
              words = 'w|na|si\u0119|nie|jest|\u017Ce|jak|co|ale|czy|po|tak|od|za|dla|ten|ta|s\u0105|by\u0107|mam|mo\u017Ce|przez|ju\u017C|tylko|te\u017C|lub|jestem|mi|ci|jej|tego|tym|tej|kt\u00F3ry|kt\u00F3re' }
}

function Write-Log([string]$message) {
    New-Item -ItemType Directory -Force $StateDir -ErrorAction SilentlyContinue | Out-Null
    Add-Content -Path $LogFile -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $message) -ErrorAction SilentlyContinue
}

function Stop-Speaker {
    if (-not (Test-Path $PidFile)) { return }
    $oldPid = Get-Content $PidFile -ErrorAction SilentlyContinue
    if ($oldPid) {
        Get-Process -Id $oldPid -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -eq 'powershell' } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Remove-Item $PidFile -ErrorAction SilentlyContinue
}

# Deletes the text and audio files that interrupted speeches left behind.
function Remove-Leftovers {
    Get-ChildItem $StateDir -ErrorAction SilentlyContinue |
        Where-Object { ($_.Name -like 'chunk-*' -or $_.Name -like 'say-*') -and $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
        Remove-Item -ErrorAction SilentlyContinue
}

# Replaces a running speech with a hidden worker process that speaks $text.
function Start-Speaker([string]$text) {
    New-Item -ItemType Directory -Force $StateDir | Out-Null
    $textPath = Join-Path $StateDir ('say-' + [guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllText($textPath, $text, [Text.Encoding]::UTF8)
    Stop-Speaker
    $proc = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$PSCommandPath`"", '-Worker', '-TextFile', "`"$textPath`"")
    Set-Content -Path $PidFile -Value $proc.Id
}

function Get-LastAnswer($payload) {
    if ($payload.last_assistant_message -is [string] -and $payload.last_assistant_message) {
        return $payload.last_assistant_message
    }
    $path = $payload.transcript_path
    if (-not $path -or -not (Test-Path $path)) { return $null }
    $lines = @(Get-Content $path -Tail 300 -Encoding UTF8)
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i] -notmatch '"type":"assistant"') { continue }
        try { $entry = $lines[$i] | ConvertFrom-Json } catch { continue }
        if ($entry.type -ne 'assistant') { continue }
        $texts = @($entry.message.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text })
        if ($texts.Count -gt 0) { return ($texts -join "`n`n") }
    }
    return $null
}

function Add-Period([string]$s) {
    if ($s -match '[.!?:;,]$') { return $s }
    return "$s."
}

# Returns the language of a paragraph among those with a voice, or $null when unclear.
function Get-TextLanguage([string]$text) {
    $best = $null; $bestScore = 0; $secondScore = 0
    foreach ($language in $Voices.Keys) {
        $hints = $LanguageHints[$language]
        if (-not $hints) { continue }
        $score = [regex]::Matches($text, "\b($($hints.words))\b", 'IgnoreCase').Count
        if ($hints.letters) { $score += [regex]::Matches($text, $hints.letters, 'IgnoreCase').Count }
        if ($score -gt $bestScore) { $secondScore = $bestScore; $bestScore = $score; $best = $language }
        elseif ($score -gt $secondScore) { $secondScore = $score }
    }
    if ($bestScore -ge 2 -and $bestScore -gt $secondScore) { return $best }
    return $null
}

# Turns markdown into speakable text: one line per run of paragraphs in the same language,
# each line starting with its language tag, e.g. "[pl] ...".
function Get-SpokenText([string]$markdown) {
    $t = $markdown -replace '(?s)```.*?```', "`n`n"
    # inline code: keep short identifiers, drop long paths/commands
    $t = [regex]::Replace($t, '`([^`]*)`', {
        param($m)
        if ($m.Groups[1].Value.Length -le 30) { $m.Groups[1].Value } else { '' }
    })
    $t = $t -replace '\[([^\]]+)\]\([^)]+\)', '$1'
    # check/cross marks become words (once the language is known); other emoji and '#' before numbers are not spoken
    $t = $t -replace '[\u2705\u2714\u2611]\uFE0F?', " $DoneMark "
    $t = $t -replace '[\u274C\u2716\u274E]\uFE0F?', " $OpenMark "
    $t = $t -replace '[\uD83C-\uD83E][\uDC00-\uDFFF]|[\u2600-\u27BF\u2B00-\u2BFF\uFE0F\u200D]', ''
    $t = $t -replace '(?<![\w#])#(?=\d)', ''
    $t = $t -replace 'https?://\S+', ''

    $tableSeparator = '^\s*\|?[\s:|-]*-{3,}[\s:|-]*$'
    $picked = @()
    foreach ($paragraph in ($t -split '\r?\n\s*\r?\n')) {
        $lines = @($paragraph -split '\r?\n')
        $parts = @()
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line -match '^\s*(-{3,}|\*{3,})\s*$' -or $line -match $tableSeparator) { continue }
            if ($line -match '^\s*\|') {
                # table: skip the header row, read each data row as one sentence
                if ($i + 1 -lt $lines.Count -and $lines[$i + 1] -match $tableSeparator) { continue }
                $cells = @($line.Trim().Trim('|') -split '\|' |
                    ForEach-Object { ($_ -replace '\*\*|__|\*', '').Trim() } | Where-Object { $_ })
                if ($cells.Count -gt 0) { $parts += Add-Period ($cells -join ', ') }
                continue
            }
            $isStructural = $line -match '^\s*(#{1,6}\s|([-*+]|\d+\.)\s)'
            $clean = $line -replace '^\s*#{1,6}\s*', '' -replace '^\s*>\s?', '' -replace '^\s*([-*+]|\d+\.)\s+', ''
            $clean = ($clean -replace '\*\*|__|\*', '' -replace '\s+', ' ').Trim()
            if (-not $clean) { continue }
            if ($isStructural) { $clean = Add-Period $clean }
            $parts += $clean
        }
        if ($parts.Count -eq 0) { continue }
        $picked += Add-Period ($parts -join ' ')
    }
    if ($picked.Count -eq 0) { return '' }

    # a paragraph with an unclear language (heading, short line, table) takes the language
    # around it; between two different ones it prefers the main language
    $detected = New-Object 'string[]' $picked.Count
    for ($i = 0; $i -lt $picked.Count; $i++) { $detected[$i] = Get-TextLanguage $picked[$i] }
    $languages = New-Object 'string[]' $picked.Count
    $previous = $null
    for ($i = 0; $i -lt $picked.Count; $i++) {
        if ($detected[$i]) { $previous = $languages[$i] = $detected[$i]; continue }
        $next = $null
        for ($j = $i + 1; $j -lt $picked.Count -and -not $next; $j++) { $next = $detected[$j] }
        $languages[$i] = if (-not $previous -and -not $next) { $DefaultLanguage }
                         elseif (-not $previous) { $next }
                         elseif (-not $next -or $previous -eq $next) { $previous }
                         elseif ($DefaultLanguage -in @($previous, $next)) { $DefaultLanguage }
                         else { $previous }
    }
    $lines = @()
    $lastLanguage = $null
    for ($i = 0; $i -lt $picked.Count; $i++) {
        $current = $languages[$i]
        $words = if ($SymbolWords.ContainsKey($current)) { $SymbolWords[$current] } else { $SymbolWords['en'] }
        $paragraph = $picked[$i].Replace($DoneMark, $words.done).Replace($OpenMark, $words.open)
        $paragraph = ($paragraph -replace '\(\s*\)', '' -replace '(?<=[\w\)])\s+([.,;:!?])', '$1' -replace '\s{2,}', ' ').Trim()
        if (-not $paragraph) { continue }
        if ($current -eq $lastLanguage) { $lines[-1] += " $paragraph" }
        else { $lines += "[$current] $paragraph"; $lastLanguage = $current }
    }

    $text = ($lines -join "`n").Trim()
    if ($text.Length -gt $MaxChars) {
        $cut = $text.Substring(0, $MaxChars)
        $end = $cut.LastIndexOfAny([char[]]'.!?')
        if ($end -gt ($MaxChars / 3)) { $text = $cut.Substring(0, $end + 1) }
        else { $text = $cut.Substring(0, [Math]::Max($cut.LastIndexOf(' '), 1)) }
    }
    return $text
}

function Split-Chunks([string]$text, [bool]$first) {
    $chunks = @()
    $current = ''
    foreach ($sentence in [regex]::Split($text, '(?<=[.!?:])\s+')) {
        $limit = if ($first -and $chunks.Count -eq 0) { $FirstChunkChars } else { $ChunkChars }
        if ($current -and ($current.Length + $sentence.Length + 1) -gt $limit) {
            $chunks += $current
            $current = $sentence
        } else {
            $current = ($current + ' ' + $sentence).Trim()
        }
    }
    if ($current) { $chunks += $current }
    return ,$chunks
}

# Splits the spoken text (lines tagged "[xx] ") into chunks, each with its language.
function Get-Chunks([string]$text) {
    $chunks = @()
    foreach ($line in ($text -split '\r?\n')) {
        $language = $DefaultLanguage
        if ($line -match '^\[([a-z]{2,3})\]\s?(.*)$') { $language = $Matches[1]; $line = $Matches[2] }
        if (-not $line.Trim()) { continue }
        foreach ($piece in (Split-Chunks $line.Trim() ($chunks.Count -eq 0))) {
            $chunks += [pscustomobject]@{ Text = $piece; Language = $language }
        }
    }
    return ,$chunks
}

function Invoke-Sapi([string]$text, [string]$language = $DefaultLanguage) {
    Add-Type -AssemblyName System.Speech
    $synth = New-Object System.Speech.Synthesis.SpeechSynthesizer
    # an installed voice of the paragraph's language, female first
    $other = $null
    if ($language -ne $DefaultLanguage) {
        $other = $synth.GetInstalledVoices() |
            Where-Object { $_.Enabled -and $_.VoiceInfo.Culture.TwoLetterISOLanguageName -eq $language } |
            Sort-Object { $_.VoiceInfo.Gender -ne 'Female' } | Select-Object -First 1
    }
    if ($other) { $synth.SelectVoice($other.VoiceInfo.Name) }
    else {
        try { $synth.SelectVoice($VoiceName) } catch {
            # preferred voice missing: use any installed voice in the language of the edge voice
            $culture = ($EdgeVoice -split '-')[0..1] -join '-'
            $sameLanguage = $synth.GetInstalledVoices() | Where-Object { $_.VoiceInfo.Culture.Name -eq $culture } | Select-Object -First 1
            if ($sameLanguage) { $synth.SelectVoice($sameLanguage.VoiceInfo.Name) }
        }
    }
    $synth.Rate = $Rate
    $synth.Speak($text)
}

function Invoke-SapiChunks($chunks) {
    foreach ($chunk in $chunks) { Invoke-Sapi $chunk.Text $chunk.Language }
}

function Invoke-Announcement([string]$key) {
    $language = if ($Announcements.ContainsKey($DefaultLanguage)) { $DefaultLanguage } else { 'en' }
    Invoke-Sapi $Announcements[$language][$key]
}

# Starts edge-tts for one chunk in the background; returns the process or $null.
function Start-EdgeSynth([string]$python, $chunk, [string]$basePath) {
    [IO.File]::WriteAllText("$basePath.txt", $chunk.Text, [Text.Encoding]::UTF8)
    $voice = if ($Voices.Contains($chunk.Language)) { $Voices[$chunk.Language] } else { $EdgeVoice }
    try {
        return Start-Process $python -WindowStyle Hidden -PassThru -ArgumentList @(
            "`"$EdgeScript`"", "`"$basePath.txt`"", "`"$basePath.mp3`"", $voice, $EdgeRate)
    } catch { return $null }
}

function Wait-EdgeSynth($process, [string]$basePath) {
    if (-not $process) { return $false }
    if (-not $process.WaitForExit($SynthTimeoutMs)) {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        return $false
    }
    $mp3 = Get-Item "$basePath.mp3" -ErrorAction SilentlyContinue
    return [bool]($mp3 -and $mp3.Length -gt 0)
}

function Invoke-Mp3([string]$path) {
    Add-Type -AssemblyName PresentationCore
    $player = New-Object System.Windows.Media.MediaPlayer
    $player.Open([Uri]$path)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not $player.NaturalDuration.HasTimeSpan -and $clock.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 50 }
    if (-not $player.NaturalDuration.HasTimeSpan) { $player.Close(); return $false }
    $length = $player.NaturalDuration.TimeSpan.TotalSeconds
    $player.Play()
    $clock.Restart()
    while ($player.Position.TotalSeconds -lt ($length - 0.05) -and $clock.Elapsed.TotalSeconds -lt ($length + 2)) {
        Start-Sleep -Milliseconds 100
    }
    $player.Close()
    return $true
}

# Plays chunk i while chunk i+1 is being synthesized; hands the rest to SAPI on any failure.
function Invoke-Edge($chunks) {
    # the installer records the verified interpreter; otherwise use whatever is on PATH
    $pythonFile = Join-Path (Split-Path $EdgeScript) 'python-path.txt'
    $python = if (Test-Path $pythonFile) { (Get-Content $pythonFile -TotalCount 1).Trim() }
              else { (Get-Command python -ErrorAction SilentlyContinue).Source }
    if (-not $python -or -not (Test-Path $EdgeScript)) { return 'no python/edge_say.py' }
    $base = [IO.Path]::Combine($StateDir, 'chunk-' + [guid]::NewGuid().ToString('N'))
    $pending = Start-EdgeSynth $python $chunks[0] "$base-0"
    for ($i = 0; $i -lt $chunks.Count; $i++) {
        $ready = Wait-EdgeSynth $pending "$base-$i"
        if (-not $ready) {
            Invoke-SapiChunks $chunks[$i..($chunks.Count - 1)]
            return "fallback sapi at chunk $($i + 1)/$($chunks.Count)"
        }
        $pending = if ($i + 1 -lt $chunks.Count) { Start-EdgeSynth $python $chunks[$i + 1] "$base-$($i + 1)" } else { $null }
        $played = Invoke-Mp3 "$base-$i.mp3"
        Remove-Item "$base-$i.txt", "$base-$i.mp3" -ErrorAction SilentlyContinue
        if (-not $played) {
            Invoke-SapiChunks $chunks[$i..($chunks.Count - 1)]
            return "fallback sapi (playback) at chunk $($i + 1)/$($chunks.Count)"
        }
    }
    return "edge ok, $($chunks.Count) chunks"
}

if ($Worker) {
    $text = [IO.File]::ReadAllText($TextFile, [Text.Encoding]::UTF8)
    Remove-Item $TextFile -ErrorAction SilentlyContinue
    $chunks = Get-Chunks $text
    if ($chunks.Count -eq 0) { exit 0 }
    if ($Engine -eq 'edge') {
        $result = Invoke-Edge $chunks
        if ($result -like 'no *') { Invoke-SapiChunks $chunks; $result = "fallback sapi ($result)" }
    } else {
        Invoke-SapiChunks $chunks
        $result = 'sapi'
    }
    $spokenLanguages = ($chunks | ForEach-Object { $_.Language } | Select-Object -Unique) -join ','
    Write-Log "worker: $result, languages $spokenLanguages"
    exit 0
}

if ($Stop) { Stop-Speaker; exit 0 }

if ($Replay) {
    $text = if (Test-Path $LastFile) { [IO.File]::ReadAllText($LastFile, [Text.Encoding]::UTF8) }
    if ($text) {
        Start-Speaker $text
        Write-Log "replay: $($text.Length) chars"
    } else {
        Stop-Speaker
        Write-Log 'replay: nothing remembered yet'
        Invoke-Announcement 'empty'
    }
    exit 0
}

if ($Toggle) {
    Stop-Speaker
    if (Test-Path $OffFlag) {
        Remove-Item $OffFlag -ErrorAction SilentlyContinue
        Write-Log 'toggle: on'
        Invoke-Announcement 'on'
    } else {
        New-Item -ItemType File -Force $OffFlag | Out-Null
        Write-Log 'toggle: off'
        Invoke-Announcement 'off'
    }
    exit 0
}

try {
    $reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
    $raw = $reader.ReadToEnd()
    if (-not $raw) { exit 0 }
    $payload = $raw | ConvertFrom-Json

    $answer = Get-LastAnswer $payload
    if (-not $answer) { exit 0 }
    $spoken = Get-SpokenText $answer
    if (-not $spoken) { exit 0 }

    if ($DryRun) { Write-Output $spoken; exit 0 }

    # remembered even while read-aloud is off, so -Replay can read it on demand
    New-Item -ItemType Directory -Force $StateDir | Out-Null
    [IO.File]::WriteAllText($LastFile, $spoken, [Text.Encoding]::UTF8)
    Remove-Leftovers    # also while read-aloud is off
    if (Test-Path $OffFlag) { exit 0 }

    Start-Speaker $spoken
    Write-Log "hook: $($spoken.Length) chars, engine $Engine"
} catch {
    # never disturb Claude Code - speech is best effort
    if ($DryRun) { Write-Output "ERROR: $_" }
}
exit 0
