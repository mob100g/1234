# ==============================================================================
# AutoTranslateLocal.ps1 (v3.0 - NLLB Quality Engine)
# Offline subtitle translation: subtitle track -> local_translate.py (NLLB-200)
# -> Hebrew SRT -> Output\<name>.mkv
# ASCII-only file for safe encoding in any editor.
# ==============================================================================

# ---------------- SETTINGS ----------------
$VideoExts          = @('.mkv', '.mp4')
$AskSubfolders      = $true     # ask whether to include subfolders
$SkipExisting       = $true     # skip videos that already have a valid file in Output\
$SaveSrt            = $true     # also save Output\SRT\<name>.srt
$HebTrackName       = -join ([char[]](0x05EA,0x05E8,0x05D2,0x05D5,0x05DD,0x0020,0x05DE,0x05D9,0x05DC,0x05D5,0x05DF))   # track name inside the MKV
$KeepImageSubs      = $true     # keep PGS/VobSub tracks in the output
$CleanOtherSubs     = $true     # clean large non-selected text tracks (> $OtherSubsMinMB)
$OtherSubsMinMB     = 1
$FilterJunkBlocks   = $true     # remove karaoke fragments, SDH tags and tiny blocks
$JunkMinDurMs       = 250
$JunkRunMinCount    = 3
$JunkSylMaxMs       = 800
$JunkRunGapMs       = 500
$JunkBigBlockChars  = 250
$JunkBigBlockMs     = 3000
$FixMicroOverlaps   = $true
$OverlapMaxMs       = 250
$FixTypos           = $true     # fix double alef, triple letters, final forms
$FixForeignLetters  = $true     # convert stray foreign letters to Hebrew
$BalanceLines       = $true     # split long one-line subtitles into two balanced lines
$BalanceMaxChars    = 45
$PhraseMinCount     = 3         # phrase report: minimum repetitions

# ---------------- ENGINE & FOLDERS ----------------
$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

$PythonExe = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python311\python.exe'
$LocalScript = Join-Path $root 'local_translate.py'
if (-not (Test-Path -LiteralPath $LocalScript)) { $LocalScript = 'H:\SteamLibrary\win 10\local_translate.py' }
$ModelDir = Join-Path $root 'nllb-200-distilled-1.3B-ct2'

$EngineDevice = 'auto'      # auto / cuda / cpu
$BeamSize     = 5
$BatchTokens  = 512         # conservative batch size for 6 GB GPUs

$DictDir   = Join-Path $root 'Dictionaries'   # Idioms.txt, Fixes.txt (shared by all series)
$GlossDir  = Join-Path $root 'Glossaries'     # <series>.txt (names, kept between seasons)
$ReportDir = Join-Path $root 'Reports'        # suspects, new names, phrase lists
$WorkDir   = Join-Path $root 'work'           # temp files, cleaned at the end
$LogDir    = Join-Path $root 'Logs'

$mkvmerge   = 'C:\Program Files\MKVToolNix\mkvmerge.exe'
$mkvextract = 'C:\Program Files\MKVToolNix\mkvextract.exe'
$skipDirs   = @('output', 'srt', 'logs', 'glossaries', 'reports', 'work', 'dictionaries')

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding  = [System.Text.Encoding]::UTF8

foreach ($d in @($DictDir, $GlossDir, $ReportDir, $WorkDir, $LogDir)) {
    [System.IO.Directory]::CreateDirectory($d) | Out-Null
}
$script:LogFile = Join-Path $LogDir ('LocalTranslate_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.log')

function Write-AppLog([string]$msg) {
    try { Add-Content -LiteralPath $script:LogFile -Value ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg) -Encoding UTF8 } catch {}
}
function Say([string]$m, [string]$c = 'Gray') {
    Write-Host $m -ForegroundColor $c
    Write-AppLog $m
}
function Exit-Script([int]$code = 0) {
    try { [Console]::CursorVisible = $true } catch {}
    Read-Host 'Press Enter to exit' | Out-Null
    exit $code
}
function U([string]$s) {
    return [regex]::Replace($s, '\\u([0-9A-Fa-f]{4})', {
        param($m)
        [string][char][Convert]::ToInt32($m.Groups[1].Value, 16)
    })
}

# ---------------- CHECKS ----------------
if (-not (Test-Path -LiteralPath $mkvmerge) -or -not (Test-Path -LiteralPath $mkvextract)) {
    Say '[!] MKVToolNix not found in C:\Program Files\MKVToolNix\' Red
    Exit-Script 1
}
if (-not (Test-Path -LiteralPath $PythonExe))   { Say "[!] Python not found: $PythonExe" Red; Exit-Script 1 }
if (-not (Test-Path -LiteralPath $LocalScript)) { Say "[!] local_translate.py not found: $LocalScript" Red; Exit-Script 1 }
if (-not (Test-Path -LiteralPath $ModelDir))    { Say "[!] Model folder not found: $ModelDir" Red; Exit-Script 1 }

# ---------------- DICTIONARY FILES (created once, you fill them) ----------------
function Initialize-DictFile([string]$path, [string[]]$header) {
    if (-not (Test-Path -LiteralPath $path)) { Set-Content -LiteralPath $path -Value $header -Encoding UTF8 }
}
Initialize-DictFile (Join-Path $DictDir 'Idioms.txt') @(
    '# Idioms: English phrase = Hebrew translation (applied before translating)',
    '# Example: break a leg=good luck',
    '# Lines starting with # are ignored.'
)
Initialize-DictFile (Join-Path $DictDir 'Fixes.txt') @(
    '# Fixes: wrong Hebrew output = correct Hebrew (applied after translating)',
    '# Lines starting with # are ignored.'
)

# ---------------- TIME & SERIES HELPERS ----------------
function Get-Ms([string]$h, [string]$m, [string]$s, [string]$frac) {
    return [long]([int]$h * 3600000 + [int]$m * 60000 + [int]$s * 1000 + [int]($frac.PadRight(3, '0').Substring(0, 3)))
}
function Format-SrtTime([long]$ms) {
    if ($ms -lt 0) { $ms = 0 }
    $h = [int][math]::Floor($ms / 3600000); $ms -= $h * 3600000
    $m = [int][math]::Floor($ms / 60000);   $ms -= $m * 60000
    $s = [int][math]::Floor($ms / 1000);    $ms -= $s * 1000
    return ('{0:D2}:{1:D2}:{2:D2},{3:D3}' -f $h, $m, $s, [int]$ms)
}
function ConvertFrom-AssTime([string]$t) {
    if ($t -match '^\s*(\d+):(\d{2}):(\d{2})[.](\d{1,3})\s*$') {
        $frac = $Matches[4]
        $msv = switch ($frac.Length) { 1 { [int]$frac * 100 } 2 { [int]$frac * 10 } default { [int]$frac } }
        return [long]([int]$Matches[1] * 3600000 + [int]$Matches[2] * 60000 + [int]$Matches[3] * 1000 + $msv)
    }
    return $null
}
function Get-SeriesName([System.IO.FileInfo]$f) {
    $raw = $f.BaseName -replace '\[[^\]]*\]|\([^\)]*\)', ' '
    $raw = $raw -replace '[\._]+', ' '
    $raw = $raw -replace '(?i)\s*(?:\bS\d{1,2}\s*E\d{1,3}\b|\bS\d{1,2}\b|\bSeason\s*\d+\b|\bEp?\s*\d{1,3}\b|\s-\s*\d{2,3}\b|\b(?:1080p|720p|480p|2160p|4K|WEB-?DL|WEBRip|BluRay|BDRip|x264|x265|HEVC|H\.?264|H\.?265|AAC|FLAC|Dual[- ]Audio)\b).*$', ''
    $clean = ([regex]::Replace($raw, '[^A-Za-z0-9\s\-]', ' ') -replace '\s+', ' ').Trim(' -')
    $generic = @('downloads','download','videos','video','output','episodes','episode','season','new_folder','temp','tmp','desktop','documents')
    if ($clean.Length -lt 3 -or ($clean.ToLower() -replace '\s+', '_') -in $generic) {
        $dir = $f.Directory
        if ($dir.Name -match '(?i)^(season\s*\d+|s\d+|specials?|extras?|ova)$' -and $null -ne $dir.Parent) { $dir = $dir.Parent }
        $clean = ($dir.Name -replace '[\\/:*?"<>|]', '_').Trim()
    }
    return ($clean -replace '[\\/:*?"<>|]', '_')
}
# ---------------- SUBTITLE READERS ----------------
function Get-SubTracks($file) {
    $json = (& $mkvmerge -J $file.FullName | Out-String) | ConvertFrom-Json
    return @($json.tracks | Where-Object { $_.type -eq 'subtitles' } | ForEach-Object {
        [pscustomobject]@{
            Id = [int]$_.id; Lang = [string]$_.properties.language; Name = [string]$_.properties.track_name
            Codec = [string]$_.codec; CodecId = [string]$_.properties.codec_id; Forced = [bool]$_.properties.forced_track
        }
    })
}

function Convert-AssToBlocks([string]$path) {
    $lines = [IO.File]::ReadAllLines($path, [System.Text.Encoding]::UTF8)
    $inEvents = $false; $fmt = $null
    $iStart = -1; $iEnd = -1; $iText = -1; $iStyle = -1; $iEffect = -1; $iName = -1
    $tmp = New-Object System.Collections.ArrayList
    $seen = @{}; $order = 0
    $songProtect = '\b(?:op|ed|opening|ending|song|lyric|lyrics|insert|theme)\b'
    $skipStyles  = 'karaoke|\bkara\b|kfx|furigana|romaji|kanji|watermark|sponsor|\bstaff\b|credits?|^(?:fx|sfx)$'
    $skipEffects = '^(template|fx|code|kfx)'
    $signStyles  = 'sign|title|caption|top|label|note|board|screen|chapter|next|preview|eyecatch|card|banner'

    foreach ($line in $lines) {
        $l = $line.Trim()
        if ($l -match '^\[(.+)\]$') { $inEvents = ($Matches[1] -ieq 'Events'); continue }
        if (-not $inEvents) { continue }
        if ($l -match '^Format:\s*(.+)$') {
            $fmt = @($Matches[1].Split(',') | ForEach-Object { $_.Trim().ToLower() })
            $iStart  = [array]::IndexOf($fmt, 'start')
            $iEnd    = [array]::IndexOf($fmt, 'end')
            $iText   = [array]::IndexOf($fmt, 'text')
            $iStyle  = [array]::IndexOf($fmt, 'style')
            $iEffect = [array]::IndexOf($fmt, 'effect')
            $iName   = [array]::IndexOf($fmt, 'name')
            if ($iName -lt 0) { $iName = [array]::IndexOf($fmt, 'actor') }
            continue
        }
        if ($l -match '^Dialogue:\s?(.*)$') {
            $dlg = $Matches[1]
            if (-not $fmt -or $iStart -lt 0 -or $iEnd -lt 0 -or $iText -lt 0) { continue }
            $parts = $dlg.Split([char[]]@(','), $fmt.Count)
            if ($parts.Count -lt $fmt.Count) { continue }

            $text = $parts[$iText]
            if ($text -match '\{[^}]*\\p[1-9][^}]*\}') { continue }      # drawing commands
            $stName = if ($iStyle -ge 0) { $parts[$iStyle].Trim() } else { '' }
            $actor  = if ($iName -ge 0)  { $parts[$iName].Trim() }  else { '' }
            $isSong = ($stName -match $songProtect)
            if ($stName -ne '' -and -not $isSong -and $stName -match $skipStyles) { continue }
            if ($iEffect -ge 0 -and -not $isSong -and $parts[$iEffect].Trim() -match $skipEffects) { continue }

            $st = ConvertFrom-AssTime $parts[$iStart]
            $en = ConvertFrom-AssTime $parts[$iEnd]
            if ($null -eq $st -or $null -eq $en -or $en -le $st) { continue }

            # Detect signs by Style OR explicit positioning (\pos, \move, top/side \an) OR non-white primary color
            $hasPosTag   = ($text -match '\{[^}]*(?:\\pos\(|\\move\(|\\an[46789]\b|\\a[5679]\b|\\frz)')
            $hasColorTag = ($text -match '\{[^}]*\\1?c&H([0-9A-Fa-f]{6})&' -and $Matches[1] -notmatch '^(?:FFFFFF|000000)$')
            $isSign      = (-not $isSong) -and (($stName -match $signStyles) -or $hasPosTag -or $hasColorTag)

            $t = $text -replace '\{[^}]*\}', ''
            $t = $t -replace '\\[Nn]', "`n"
            $t = $t -replace '\\h', ' '
            $ls = @($t -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
            if ($ls.Count -eq 0) { continue }
            if (($ls -join ' ') -match '^m\s+-?\d+(\.\d+)?\s+-?\d+') { continue }

            $key = "$st|$en|" + ($ls -join '~')
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true; $order++
            [void]$tmp.Add([pscustomobject]@{
                StartMs = $st; EndMs = $en; Order = $order; Lines = [string[]]$ls
                Sign = [bool]$isSign; Song = [bool]$isSong; Actor = [string]$actor
            })
        }
    }
    return @($tmp | Sort-Object StartMs, Order)
}

function Read-SrtBlocks([string]$path) {
    $text  = [IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
    $lines = $text.Replace("`r`n", "`n").Replace("`r", "`n") -split "`n"
    $tsRe  = '^\s*(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})'

    $raw = @(); $curStart = $null; $curEnd = $null; $curLines = @()
    foreach ($ln in $lines) {
        if ($ln -match $tsRe) {
            if ($null -ne $curStart -and @($curLines).Count -gt 0) { $raw += ,@{ S = $curStart; E = $curEnd; L = @($curLines) } }
            $curStart = Get-Ms $Matches[1] $Matches[2] $Matches[3] $Matches[4]
            $curEnd   = Get-Ms $Matches[5] $Matches[6] $Matches[7] $Matches[8]
            $curLines = @()
            continue
        }
        if ($null -eq $curStart) { continue }
        $t = (($ln -replace '\{[^}]*\}', '') -replace '</?(?:i|b|u|s|font|span)(?:\s[^>]*)?>', '').Trim()
        if ($t -eq '') {
            if (@($curLines).Count -gt 0) { $raw += ,@{ S = $curStart; E = $curEnd; L = @($curLines) } }
            $curStart = $null; $curLines = @()
            continue
        }
        $curLines += $t
    }
    if ($null -ne $curStart -and @($curLines).Count -gt 0) { $raw += ,@{ S = $curStart; E = $curEnd; L = @($curLines) } }

    $out = @()
    foreach ($b in ($raw | Sort-Object { $_.S })) {
        if ($b.E -gt $b.S) {
            $out += [pscustomobject]@{
                StartMs = [long]$b.S; EndMs = [long]$b.E; Lines = [string[]]$b.L
                Sign = $false; Song = $false; Actor = ''
            }
        }
    }
    # SRT has no ASS style/position metadata. Conservatively identify short, title-like
    # blocks that overlap a much longer dialogue line, so background on-screen text
    # can use the existing sign/dialogue filtering instead of being glued to speech.
    $arr = @($out)
    for ($i = 0; $i -lt $arr.Count; $i++) {
        $b = $arr[$i]
        $shortText = (@($b.Lines) -join ' ').Trim()
        $wordCount = @($shortText -split '\s+' | Where-Object { $_ -ne '' }).Count
        if ($shortText.Length -gt 34 -or $wordCount -gt 4 -or $shortText -match '[.!?…]$' -or $shortText -match '^[-–—]') { continue }
        for ($j = 0; $j -lt $arr.Count; $j++) {
            if ($i -eq $j) { continue }
            $other = $arr[$j]
            if ($other.StartMs -ge $b.EndMs -or $other.EndMs -le $b.StartMs) { continue }
            $otherText = (@($other.Lines) -join ' ').Trim()
            $otherWords = @($otherText -split '\s+' | Where-Object { $_ -ne '' }).Count
            if ($otherText.Length -ge [Math]::Max(28, [int]($shortText.Length * 1.6)) -or $otherWords -ge 5) {
                $b.Sign = $true
                break
            }
        }
    }
    return $arr
}

# ---------------- CLEANING ----------------
function Add-RunToFinal($run, $final) {
    if ($run.Count -ge $JunkRunMinCount) { return }
    foreach ($r in $run) { [void]$final.Add($r) }
}

function Remove-JunkBlocks($blocks) {
    $sdhRx = '^[\[\(]\s*(?:music|singing|sighs?|laughs?|laughter|chuckles?|giggles?|groans?|gasps?|pants?|panting|grunts?|screams?|crying|sobs?|sobbing|coughs?|coughing|sneezes?|snorts?|sniffs?|yawns?|applause|cheering|cheers|clapping|footsteps|door\s+\w+|phone\s+\w+|bell\s+\w+|silence|inaudible|indistinct|instrumental|vocalizing|humming|whistling|screaming|shouting|whispering|murmuring|muttering|breathing|heartbeat|thunder|wind|rain|explosion|gunshot|siren|alarm|camera\s+\w+|static|beeps?|buzzing)\s*[\]\)]$'

    $pre = New-Object System.Collections.ArrayList
    foreach ($b in $blocks) {
        $joined = (@($b.Lines) -join ' ').Trim()
        $dur = $b.EndMs - $b.StartMs
        if ($joined.Length -gt $JunkBigBlockChars -and $dur -lt $JunkBigBlockMs) { continue }
        if ($joined -match $sdhRx) { continue }
        if ($dur -lt $JunkMinDurMs) { continue }
        [void]$pre.Add($b)
    }

    $keep = New-Object System.Collections.ArrayList
    $prevDur = 0
    foreach ($b in $pre) {
        $dur = $b.EndMs - $b.StartMs
        if ($keep.Count -gt 0) {
            $p = $keep[$keep.Count - 1]
            $same  = (($p.Lines -join '~') -ceq ($b.Lines -join '~'))
            $chain = ($dur -lt 1000 -and $prevDur -lt 1000 -and ($b.StartMs - $p.EndMs) -le 100)
            if ($same -and ($b.StartMs -lt $p.EndMs -or $chain)) {
                if ($b.EndMs -gt $p.EndMs) { $p.EndMs = $b.EndMs }
                $prevDur = $dur
                continue
            }
        }
        [void]$keep.Add($b)
        $prevDur = $dur
    }
    $final = New-Object System.Collections.ArrayList
    $run   = New-Object System.Collections.ArrayList
    foreach ($b in $keep) {
        $txt  = ([string]$b.Lines[0]).Trim()
        $dur  = $b.EndMs - $b.StartMs
        $isRank = ($txt -cmatch '^[SABCDEF]$')
        $isSyl = ($b.Lines.Count -eq 1) -and (-not $isRank) -and (
            (($dur -lt $JunkSylMaxMs) -and ($txt -match '^\p{L}{1,4}[.,\u2026]*$')) -or ($txt -match '^\p{L}$'))
        $gapOk = ($run.Count -eq 0) -or (($b.StartMs - $run[$run.Count - 1].EndMs) -le $JunkRunGapMs)

        if ($isSyl -and -not $gapOk) {
            Add-RunToFinal $run $final
            $run.Clear()
        }
        if ($isSyl) { [void]$run.Add($b); continue }
        Add-RunToFinal $run $final
        $run.Clear()
        [void]$final.Add($b)
    }
    Add-RunToFinal $run $final
    return $final.ToArray()
}

function Remove-DuplicateSongRomaji($blocks) {
    # When two song blocks share identical timestamps (Romaji + English), drop the Romaji one
    $arr = @($blocks)
    if ($arr.Count -lt 2) { return $arr }
    $enCommon = '\b(?:the|you|my|me|to|in|is|are|was|love|sky|heart|world|dream|light|night|day|time|way|never|always|forever|with|without|your|our|we|i|and|but|for|of|on|all|so|just|know|feel|see|can|will|don''t|i''m|it''s)\b'
    $drop = @{}
    for ($i = 0; $i -lt $arr.Count; $i++) {
        if ($drop.ContainsKey($i)) { continue }
        $a = $arr[$i]
        for ($j = $i + 1; $j -lt $arr.Count; $j++) {
            $b = $arr[$j]
            if ($b.StartMs -ne $a.StartMs) { break }
            if ($b.EndMs -ne $a.EndMs) { continue }
            if (-not ($a.Song -or $b.Song)) { continue }
            $ta = (@($a.Lines) -join ' ').ToLower()
            $tb = (@($b.Lines) -join ' ').ToLower()
            $aEn = ([regex]::Matches($ta, $enCommon)).Count
            $bEn = ([regex]::Matches($tb, $enCommon)).Count
            if ($aEn -ge 1 -and $bEn -eq 0 -and $tb -match '^[a-z\s''\-.,!?]+$') { $drop[$j] = $true }
            elseif ($bEn -ge 1 -and $aEn -eq 0 -and $ta -match '^[a-z\s''\-.,!?]+$') { $drop[$i] = $true; break }
        }
    }
    if ($drop.Count -eq 0) { return $arr }
    $res = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $arr.Count; $i++) { if (-not $drop.ContainsKey($i)) { [void]$res.Add($arr[$i]) } }
    return $res.ToArray()
}

function Merge-SameTimeBlocks($blocks) {
    # Merge only blocks with identical timestamps AND same type (dialogue+dialogue or sign+sign)
    $res = New-Object System.Collections.ArrayList
    foreach ($b in $blocks) {
        $merged = $false
        for ($k = $res.Count - 1; $k -ge 0; $k--) {
            $p = $res[$k]
            if ($p.StartMs -ne $b.StartMs) { break }
            if ($p.EndMs -eq $b.EndMs -and ([bool]$p.Sign -eq [bool]$b.Sign)) {
                $all = New-Object System.Collections.ArrayList
                foreach ($x in $p.Lines) { [void]$all.Add($x) }
                foreach ($x in $b.Lines) { if (-not $all.Contains($x)) { [void]$all.Add($x) } }
                $p.Lines = [string[]]$all.ToArray()
                $merged = $true
                break
            }
        }
        if (-not $merged) { [void]$res.Add($b) }
    }
    return $res.ToArray()
}

function Repair-MicroOverlaps($blocks) {
    $arr = @($blocks)
    if (-not $FixMicroOverlaps -or $arr.Count -lt 2) { return $arr }
    for ($i = 0; $i -lt ($arr.Count - 1); $i++) {
        $cur = $arr[$i]; $next = $arr[$i + 1]
        if ($cur.EndMs -gt $next.StartMs) {
            $ov = [long]$cur.EndMs - [long]$next.StartMs
            $newEnd = [long]$next.StartMs - 1
            if ($ov -le $OverlapMaxMs -and ($newEnd - [long]$cur.StartMs) -ge 350 -and $cur.EndMs -le ($next.EndMs + $OverlapMaxMs)) {
                $cur.EndMs = $newEnd
            }
        }
    }
    return $arr
}

# ---------------- HEBREW TYPO REPAIR & BALANCED SPLIT ----------------
$script:ToFinal   = @{ (U '\u05DB') = (U '\u05DA'); (U '\u05DE') = (U '\u05DD'); (U '\u05E0') = (U '\u05DF'); (U '\u05E4') = (U '\u05E3'); (U '\u05E6') = (U '\u05E5') }
$script:ToRegular = @{ (U '\u05DA') = (U '\u05DB'); (U '\u05DD') = (U '\u05DE'); (U '\u05DF') = (U '\u05E0'); (U '\u05E3') = (U '\u05E4'); (U '\u05E5') = (U '\u05E6') }
$script:ValidDoubleAlef = @(
    '\u05D0\u05D0\u05D4\u05D1','\u05D0\u05D0\u05D4\u05D5\u05D1','\u05D0\u05D0\u05E1\u05D5\u05E3','\u05D0\u05D0\u05DE\u05D5\u05E8',
    '\u05D0\u05D0\u05E8\u05D5\u05D6','\u05D0\u05D0\u05D7\u05D5\u05D6','\u05D0\u05D0\u05D5\u05DB\u05DC','\u05D0\u05D0\u05DE\u05D9\u05DF',
    '\u05D0\u05D0\u05E9\u05E8','\u05D0\u05D0\u05D5\u05E9\u05E8','\u05D0\u05D0\u05E8\u05D2\u05DF','\u05D0\u05D0\u05E1\u05D5\u05E8',
    '\u05D0\u05D0\u05D1\u05D3','\u05D0\u05D0\u05D7\u05E8','\u05D0\u05D0\u05DC\u05E5','\u05D0\u05D0\u05DE\u05E5',
    '\u05D0\u05D0\u05DB\u05D6\u05D1','\u05D0\u05D0\u05EA\u05E8','\u05D0\u05D0\u05E8\u05D7','\u05D0\u05D0\u05D9\u05E5',
    '\u05D0\u05D0\u05E9\u05D9\u05DD','\u05D0\u05D0\u05D9\u05D9\u05DD','\u05D0\u05D0\u05D9\u05E8','\u05D0\u05D0\u05E8\u05D9\u05DA',
    '\u05D0\u05D0\u05E4\u05E9\u05E8','\u05D0\u05D0\u05DE\u05EA','\u05D0\u05D0\u05DB\u05DC','\u05D0\u05D0\u05DB\u05D9\u05DC',
    '\u05D0\u05D0\u05D7\u05DC','\u05D0\u05D0\u05DE\u05E8','\u05D0\u05D0\u05E4\u05D4','\u05D0\u05D0\u05D1\u05E7'
) | ForEach-Object { U $_ }

function Repair-HebrewText([string]$ln) {
    if (-not $FixTypos -or $ln -notmatch '[\u05D0-\u05EA]') { return $ln }
    # Double alef
    $ln = [regex]::Replace($ln, '[\u05D0-\u05EA''\u05F3\u05F4]+', {
        param($m)
        $w = $m.Value
        if ($w -notmatch '\u05D0\u05D0') { return $w }
        for ($k = 0; $k -le 2; $k++) {
            if ($w.Length -le $k) { break }
            if ($k -gt 0 -and $w.Substring(0, $k) -notmatch '^[\u05D5\u05E9\u05D4\u05D1\u05DB\u05DC\u05DE\u05D9\u05EA\u05E0]+$') { break }
            if ($script:ValidDoubleAlef -contains $w.Substring($k)) { return $w }
        }
        return ($w -replace '\u05D0{2,}', ([string][char]0x05D0))
    })
    # Final forms inside words / regular forms at end of words
    $ln = [regex]::Replace($ln, '[\u05D0-\u05EA''"\u05F3\u05F4]+', {
        param($m)
        $tok = $m.Value
        if ($tok -match '["\u05F4]') { return $tok }
        $c = $tok.ToCharArray()
        if ($c.Length -lt 2) { return $tok }
        $last = $c.Length - 1
        for ($i = 0; $i -le $last; $i++) {
            $s = [string]$c[$i]
            if ($i -lt $last) {
                if ($script:ToRegular.ContainsKey($s) -and [string]$c[$i + 1] -match '[\u05D0-\u05EA]') { $c[$i] = [char]$script:ToRegular[$s] }
            }
            elseif ($s -ne (U '\u05E4') -and $script:ToFinal.ContainsKey($s) -and [string]$c[$i - 1] -match '[\u05D0-\u05EA]') { $c[$i] = [char]$script:ToFinal[$s] }
        }
        return (-join $c)
    })
    return $ln
}

$script:BalanceBind = @(
    '\u05E9\u05DC','\u05D0\u05EA','\u05E2\u05DC','\u05D0\u05DC','\u05E2\u05DD','\u05DB\u05D9','\u05D0\u05DD','\u05D0\u05D5','\u05D2\u05DD','\u05DC\u05D0',
    '\u05DB\u05DC','\u05E2\u05D3','\u05DE\u05DF','\u05D1\u05DC\u05D9','\u05DC\u05E4\u05D9','\u05D0\u05E6\u05DC','\u05D1\u05D9\u05DF','\u05DB\u05DE\u05D5','\u05D0\u05E9\u05E8'
) | ForEach-Object { U $_ }

function Split-BalancedLine([string]$ln) {
    $t = $ln.Trim()
    if ($t.Length -le $BalanceMaxChars -or $t.StartsWith([string][char]0x2022) -or $t -notmatch '[\u05D0-\u05EA]') { return @($ln) }
    $mid = [int][Math]::Floor($t.Length / 2)
    $best = -1; $bestScore = 99999
    for ($i = 8; $i -lt ($t.Length - 8); $i++) {
        if ($t[$i] -ne ' ') { continue }
        $score = [Math]::Abs($i - $mid)
        if (@(',', '.', '?', '!', ';', ':', ([string][char]0x2026)) -contains [string]$t[$i - 1]) { $score -= 15 }
        if ($script:BalanceBind -contains ($t.Substring(0, $i) -split ' ')[-1]) { $score += 8 }
        if ($score -lt $bestScore) { $bestScore = $score; $best = $i }
    }
    if ($best -lt 0) { return @($ln) }
    return @($t.Substring(0, $best).Trim(), $t.Substring($best + 1).Trim())
}

function Format-BalancedBlocks($blocks) {
    $arr = @($blocks)
    foreach ($b in $arr) {
        $newLines = New-Object System.Collections.ArrayList
        foreach ($l in @($b.Lines)) { [void]$newLines.Add((Repair-HebrewText ([string]$l))) }
        $b.Lines = [string[]]$newLines.ToArray()
        if (@($b.Lines).Count -eq 1) {
            $parts = @(Split-BalancedLine ([string]$b.Lines[0]))
            if ($parts.Count -eq 2) { $b.Lines = [string[]]$parts }
        }
    }
    return $arr
}

function Write-HebrewSrt($blocks, [string]$path) {
    $rlm = [string][char]0x200F
    $sb = New-Object System.Text.StringBuilder
    $n = 0
    foreach ($b in $blocks) {
        $n++
        [void]$sb.Append("$n`r`n$(Format-SrtTime $b.StartMs) --> $(Format-SrtTime $b.EndMs)`r`n")
        foreach ($ln in @($b.Lines)) {
            $t = ([string]$ln).Trim()
            if ($t -eq '') { continue }
            if ($t -match '[\u05D0-\u05EA]') { $t = $rlm + $t + $rlm }
            [void]$sb.Append("$t`r`n")
        }
        [void]$sb.Append("`r`n")
    }
    [IO.File]::WriteAllText($path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
}

function Test-ValidOutputMkv([string]$outPath) {
    if (-not (Test-Path -LiteralPath $outPath -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $outPath).Length -lt 1MB) { return $false }
    try {
        $json = (& $mkvmerge -J $outPath 2>$null | Out-String) | ConvertFrom-Json
        return (@($json.tracks | Where-Object { $_.type -eq 'subtitles' -and $_.properties.language -eq 'heb' }).Count -gt 0)
    } catch { return $false }
}

function Get-CleanedOtherTracks($v, $tracks, [int]$selectedId) {
    $res = New-Object System.Collections.ArrayList
    if (-not $CleanOtherSubs) { return $res.ToArray() }
    $minBytes = [long]($OtherSubsMinMB * 1MB)
    $cands = New-Object System.Collections.ArrayList
    foreach ($o in $tracks) {
        if ([int]$o.Id -eq $selectedId) { continue }
        if (([string]$o.Lang -in @('heb', 'he', 'iw')) -and (([string]$o.Name).Trim() -eq $HebTrackName)) { continue }
        $kind = if ($o.CodecId -match '^S_TEXT/(ASS|SSA)$') { 'ass' } elseif ($o.CodecId -eq 'S_TEXT/UTF8') { 'srt' } else { $null }
        if ($null -ne $kind) { [void]$cands.Add([pscustomobject]@{ Track = $o; Kind = $kind }) }
    }
    if ($cands.Count -eq 0) { return $res.ToArray() }

    $src = $v.FullName; $tmpMkv = ''; $idMap = @{}
    foreach ($c in $cands) { $idMap[[int]$c.Track.Id] = [string]$c.Track.Id }
    if ($v.Extension -ieq '.mp4') {
        $tmpMkv = Join-Path $WorkDir ($v.BaseName + '_extra_conv.mkv')
        & $mkvmerge -o $tmpMkv -A -D $v.FullName | Out-Null
        $src = $tmpMkv
        $sorted = @($tracks | Sort-Object Id)
        for ($k = 0; $k -lt $sorted.Count; $k++) { if ($idMap.ContainsKey([int]$sorted[$k].Id)) { $idMap[[int]$sorted[$k].Id] = [string]$k } }
    }
    foreach ($c in $cands) {
        $tid = [int]$c.Track.Id
        $rawOut = Join-Path $WorkDir ($v.BaseName + "_extra_$tid.$($c.Kind)")
        $null = & $mkvextract tracks $src "$($idMap[$tid]):$rawOut" 2>&1
        if (-not (Test-Path -LiteralPath $rawOut)) { continue }
        if ((Get-Item -LiteralPath $rawOut).Length -le $minBytes) { Remove-Item -LiteralPath $rawOut -Force; continue }
        $blks = if ($c.Kind -eq 'ass') { @(Convert-AssToBlocks $rawOut) } else { @(Read-SrtBlocks $rawOut) }
        Remove-Item -LiteralPath $rawOut -Force
        if ($FilterJunkBlocks -and $blks.Count -gt 0) { $blks = @(Remove-JunkBlocks $blks) }
        $blks = @(Merge-SameTimeBlocks $blks)
        $blks = @(Repair-MicroOverlaps $blks)
        if ($blks.Count -gt 0) {
            $cleanSrt = Join-Path $WorkDir ($v.BaseName + "_clean_$tid.srt")
            Write-HebrewSrt $blks $cleanSrt
            [void]$res.Add([pscustomobject]@{ TrackId = $tid; Lang = $c.Track.Lang; Name = $c.Track.Name; Forced = $c.Track.Forced; Path = $cleanSrt })
        }
    }
    if ($tmpMkv -ne '') { Remove-Item -LiteralPath $tmpMkv -Force -ErrorAction SilentlyContinue }
    return $res.ToArray()
}

function Invoke-Mux($v, $tracks, [int]$selectedId, [string]$hebSrt, [string]$outVideo) {
    $outDir  = Split-Path -Parent $outVideo
    $tempOut = Join-Path $outDir ($v.BaseName + '._partial.mkv')
    Remove-Item -LiteralPath $tempOut -Force -ErrorAction SilentlyContinue

    $cleaned = @(Get-CleanedOtherTracks $v $tracks $selectedId)
    $replaced = @{}
    foreach ($c in $cleaned) { $replaced[[int]$c.TrackId] = $true }

    $mkvArgs = New-Object System.Collections.ArrayList
    [void]$mkvArgs.Add('-o'); [void]$mkvArgs.Add($tempOut)
    $keep = New-Object System.Collections.ArrayList
    foreach ($o in $tracks) {
        $cid = [string]$o.CodecId
        $isImage = ($cid -ne '') -and ($cid -notmatch '^S_TEXT/')
        if ($isImage -and -not $KeepImageSubs) { continue }
        $isOldHeb = ([string]$o.Lang -in @('heb', 'he', 'iw')) -and (([string]$o.Name).Trim() -eq $HebTrackName)
        if ($isOldHeb -or $replaced.ContainsKey([int]$o.Id)) { continue }
        [void]$keep.Add([string]$o.Id)
        [void]$mkvArgs.Add('--default-track-flag'); [void]$mkvArgs.Add("$($o.Id):0")
    }
    if ($keep.Count -gt 0) { [void]$mkvArgs.Add('--subtitle-tracks'); [void]$mkvArgs.Add(($keep -join ',')) }
    else                   { [void]$mkvArgs.Add('--no-subtitles') }

    [void]$mkvArgs.Add($v.FullName)
    [void]$mkvArgs.Add('--language');           [void]$mkvArgs.Add('0:heb')
    [void]$mkvArgs.Add('--track-name');         [void]$mkvArgs.Add("0:$HebTrackName")
    [void]$mkvArgs.Add('--sub-charset');        [void]$mkvArgs.Add('0:UTF-8')
    [void]$mkvArgs.Add('--default-track-flag'); [void]$mkvArgs.Add('0:yes')
    [void]$mkvArgs.Add($hebSrt)

    foreach ($c in $cleaned) {
        if ($c.Lang -ne '') { [void]$mkvArgs.Add('--language'); [void]$mkvArgs.Add("0:$($c.Lang)") }
        if ($c.Name -ne '') { [void]$mkvArgs.Add('--track-name'); [void]$mkvArgs.Add("0:$($c.Name)") }
        [void]$mkvArgs.Add('--sub-charset'); [void]$mkvArgs.Add('0:UTF-8')
        [void]$mkvArgs.Add('--default-track-flag'); [void]$mkvArgs.Add('0:no')
        if ($c.Forced) { [void]$mkvArgs.Add('--forced-display-flag'); [void]$mkvArgs.Add('0:yes') }
        [void]$mkvArgs.Add($c.Path)
    }

    $mkvOut = & $mkvmerge $mkvArgs.ToArray() 2>&1
    $code = $LASTEXITCODE
    foreach ($c in $cleaned) { Remove-Item -LiteralPath $c.Path -Force -ErrorAction SilentlyContinue }
    if ($code -lt 2 -and (Test-Path -LiteralPath $tempOut)) {
        Move-Item -LiteralPath $tempOut -Destination $outVideo -Force
        return $true
    }
    Say "  [!] mkvmerge failed (code $code)." Red
    @($mkvOut) | Select-Object -Last 3 | ForEach-Object { Say "      $_" DarkRed }
    Remove-Item -LiteralPath $tempOut -Force -ErrorAction SilentlyContinue
    return $false
}
# ---------------- DICTIONARY HELPERS ----------------
$phraseStop = @('i','you','it','the','a','an','is','to','of','and','that','this','we','he','she','they','me','my',
                'on','in','so','no','yes','oh','what','do','not','be','are','was','just','for','with','at','but','if','or')

function Add-PhraseCounts([hashtable]$counts, [string[]]$lines) {
    $txt = ((@($lines) -join ' ').ToLower()) -replace "[^a-z' ]", ' '
    $w = @($txt -split '\s+' | Where-Object { $_ -ne '' })
    for ($i = 0; $i -le $w.Count - 3; $i++) {
        $tri = @($w[$i], $w[$i + 1], $w[$i + 2])
        $content = @($tri | Where-Object { $phraseStop -notcontains $_ })
        if ($content.Count -eq 0) { continue }
        $ph = $tri -join ' '
        $counts[$ph] = 1 + [int]$counts[$ph]
    }
}

function Write-PhraseReport([hashtable]$counts, [string]$path) {
    $top = @($counts.GetEnumerator() | Where-Object { $_.Value -ge $PhraseMinCount } |
             Sort-Object -Property Value -Descending | Select-Object -First 150)
    $rep = New-Object System.Collections.ArrayList
    [void]$rep.Add('# Frequent phrases in the English source. Useful ones go to Dictionaries\Idioms.txt as English=Hebrew.')
    foreach ($e in $top) { [void]$rep.Add(('{0,4} | {1}' -f $e.Value, $e.Key)) }
    Set-Content -LiteralPath $path -Value $rep.ToArray() -Encoding UTF8
}

function Test-IsExcluded([string]$dirPath, [string]$base) {
    $rel = $dirPath.Substring([Math]::Min($base.Length, $dirPath.Length))
    foreach ($seg in ($rel -split '[\\/]')) {
        if ($skipDirs -contains $seg.ToLower()) { return $true }
    }
    return $false
}

# ==============================================================================
# 1. FIND VIDEOS
# ==============================================================================
$inputs = @($args)
if ($inputs.Count -eq 0) {
    $ans = Read-Host 'Folder with videos (Enter = current folder)'
    if ([string]::IsNullOrWhiteSpace($ans)) { $ans = (Get-Location).Path }
    $inputs = @($ans.Trim('"'))
}

$found = New-Object System.Collections.ArrayList
$singleAns = $null
foreach ($p in $inputs) {
    if (Test-Path -LiteralPath $p -PathType Container) {
        $folder = (Get-Item -LiteralPath $p).FullName
        $subDirs = @(Get-ChildItem -LiteralPath $folder -Directory | Where-Object { $skipDirs -notcontains $_.Name.ToLower() })
        $recurse = $false
        if ($AskSubfolders -and $subDirs.Count -gt 0) {
            $ansSub = Read-Host "Folder '$(Split-Path $folder -Leaf)' has $($subDirs.Count) subfolder(s). Include them? (Enter = no, 2 = yes)"
            $recurse = ($ansSub -eq '2')
        }
        $items = if ($recurse) { Get-ChildItem -LiteralPath $folder -File -Recurse } else { Get-ChildItem -LiteralPath $folder -File }
        foreach ($it in $items) {
            if ($VideoExts -notcontains $it.Extension.ToLower()) { continue }
            if (Test-IsExcluded $it.DirectoryName $folder) { continue }
            [void]$found.Add($it)
        }
    }
    elseif (Test-Path -LiteralPath $p -PathType Leaf) {
        $fi = Get-Item -LiteralPath $p
        if ($VideoExts -contains $fi.Extension.ToLower()) {
            if ($null -eq $singleAns) {
                $singleAns = Read-Host "Dropped '$($fi.Name)'. (Enter = whole folder, 2 = only this file)"
            }
            if ($singleAns -eq '2') { [void]$found.Add($fi) }
            else {
                foreach ($it in (Get-ChildItem -LiteralPath $fi.DirectoryName -File)) {
                    if ($VideoExts -contains $it.Extension.ToLower()) { [void]$found.Add($it) }
                }
            }
        }
    }
}

$videoFiles = @($found | Sort-Object FullName -Unique)
if ($videoFiles.Count -eq 0) { Say 'No video files found.' Yellow; Exit-Script }
Say "`nFound $($videoFiles.Count) video(s)." Cyan

# ==============================================================================
# 2. PREPARE EVERY EPISODE (extract, clean, write JSON for the engine)
# ==============================================================================
$memory       = @{}
$jobs         = New-Object System.Collections.ArrayList
$jobInfo      = New-Object System.Collections.ArrayList
$report       = New-Object System.Collections.ArrayList
$phraseCounts = @{}

foreach ($v in $videoFiles) {
    $outDir   = Join-Path $v.DirectoryName 'Output'
    $outVideo = Join-Path $outDir ($v.BaseName + '.mkv')
    Say "`n[$($v.Name)]" Cyan

    if ($SkipExisting -and (Test-ValidOutputMkv $outVideo)) { Say '  Already done (Output), skipping.' Green; continue }

    try { $tracks = @(Get-SubTracks $v) }
    catch { Say "  Cannot read file: $($_.Exception.Message)" Red; continue }
    if ($tracks.Count -eq 0) { Say '  No subtitle tracks, skipping.' Yellow; continue }
    foreach ($t in $tracks) { Say ('  ID {0} | {1} | {2} | {3}' -f $t.Id, $t.Lang, $t.Name, $t.Codec) Yellow }

    $sig = ($tracks | ForEach-Object { "$($_.Id)|$($_.Lang)|$($_.Name)|$($_.CodecId)" }) -join ';'
    $sel = $null
    if ($memory.ContainsKey($sig)) { $sel = $memory[$sig]; Say "  Track $sel (remembered)." Green }
    elseif ($tracks.Count -eq 1)   { $sel = $tracks[0].Id; Say "  Track $sel (only one)." Green }
    else {
        while ($true) {
            $in = Read-Host "Track ID ('s' = skip)"
            if ($in -ieq 's') { break }
            $num = 0
            if ([int]::TryParse($in, [ref]$num) -and (@($tracks | ForEach-Object { $_.Id }) -contains $num)) { $sel = $num; break }
            Say '  Invalid ID.' Red
        }
        if ($null -eq $sel) { Say '  Skipped.'; continue }
        if ((Read-Host '  Remember this choice for the same layout? (Enter = yes, 2 = no)') -ne '2') { $memory[$sig] = $sel }
    }

    $chosen = @($tracks | Where-Object { $_.Id -eq $sel })[0]
    $cid = [string]$chosen.CodecId
    $cnm = [string]$chosen.Codec
    $isImg = ($cid -match 'S_HDMV|S_VOBSUB|S_DVBSUB') -or ($cnm -match 'PGS|VobSub|DVB')
    if ($isImg) { Say "  Image subtitles can't be translated - skipping." Red; continue }
    $kind = if ($cid -cmatch 'S_TEXT/(ASS|SSA)' -or $cnm -cmatch 'SubStation|ASS|SSA') { 'ass' } else { 'srt' }

    # --- extract ---
    $srcFile  = $v.FullName; $tempMkv = ''; $targetId = [string]$sel
    if ($v.Extension -ieq '.mp4') {
        $tempMkv = Join-Path $WorkDir ($v.BaseName + '_conv.mkv')
        & $mkvmerge -o $tempMkv -A -D $v.FullName | Out-Null
        $srcFile = $tempMkv
        $sorted = @($tracks | Sort-Object Id)
        for ($k = 0; $k -lt $sorted.Count; $k++) { if ($sorted[$k].Id -eq $sel) { $targetId = [string]$k; break } }
    }
    $rawPath = Join-Path $WorkDir ($v.BaseName + '_sub.' + $kind)
    Remove-Item -LiteralPath $rawPath -Force -ErrorAction SilentlyContinue
    $null = & $mkvextract tracks $srcFile "$($targetId):$rawPath" 2>&1
    if ($tempMkv -ne '') { Remove-Item -LiteralPath $tempMkv -Force -ErrorAction SilentlyContinue }
    if (-not (Test-Path -LiteralPath $rawPath)) {
        Say '  [!] Subtitle extraction failed.' Red
        [void]$report.Add([pscustomobject]@{ Name = $v.Name; Lines = 0; Suspects = 0; Status = 'EXTRACT FAILED' })
        continue
    }

    # --- read and clean ---
    $raw0 = if ($kind -eq 'ass') { @(Convert-AssToBlocks $rawPath) } else { @(Read-SrtBlocks $rawPath) }
    Remove-Item -LiteralPath $rawPath -Force -ErrorAction SilentlyContinue
    $blocks = @($raw0)
    $before = $blocks.Count
    if ($FilterJunkBlocks -and $before -gt 0) { $blocks = @(Remove-JunkBlocks $blocks) }
    $blocks = @(Remove-DuplicateSongRomaji $blocks)
    $blocks = @(Merge-SameTimeBlocks $blocks)
    $blocks = @(Repair-MicroOverlaps $blocks)
    $after = $blocks.Count
    if ($after -eq 0) {
        Say '  [!] No subtitle blocks left after cleaning.' Red
        [void]$report.Add([pscustomobject]@{ Name = $v.Name; Lines = 0; Suspects = 0; Status = 'NO BLOCKS' })
        continue
    }
    Say "  $before blocks -> $after after cleaning." DarkGray

    # --- series name, phrase counts ---
    $seriesName = Get-SeriesName $v
    if (-not $phraseCounts.ContainsKey($seriesName)) { $phraseCounts[$seriesName] = @{} }
    foreach ($b in $blocks) { if (-not $b.Sign) { Add-PhraseCounts $phraseCounts[$seriesName] $b.Lines } }

    # --- JSON for local_translate.py ---
    $jobName = ('{0:D3}_{1}' -f ($jobs.Count + 1), ($v.BaseName -replace '[^\p{L}\p{N}_.-]', '_'))
    $inPath  = Join-Path $WorkDir ($jobName + '_in.json')
    $outJson = Join-Path $WorkDir ($jobName + '_out.json')

    $inList = New-Object System.Collections.ArrayList
    $idn = 0
    foreach ($b in $blocks) {
        $idn++
        [void]$inList.Add([ordered]@{
            id    = $idn
            start = [long]$b.StartMs
            end   = [long]$b.EndMs
            lines = [string[]]@($b.Lines)
            sign  = [bool]$b.Sign
            actor = [string]$b.Actor
        })
    }
    ([ordered]@{ blocks = @($inList.ToArray()) } | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $inPath -Encoding UTF8

    $autoGlossary = Join-Path $ReportDir ($seriesName + '_new_names.txt')
    [void]$jobs.Add([ordered]@{
        name               = $jobName
        input              = $inPath
        output             = $outJson
        # Load the auto-generated series names first; explicit user glossaries
        # later in the list take precedence over unlocked automatic entries.
        glossary_files     = @($autoGlossary, (Join-Path $GlossDir ($seriesName + '.txt')), (Join-Path $v.DirectoryName 'Glossary.txt'))
        auto_glossary_file = $autoGlossary
    })
    [void]$jobInfo.Add([pscustomobject]@{
        Name = $jobName; Video = $v; Tracks = $tracks; SelectedId = [int]$sel; OutVideo = $outVideo; Json = $outJson; Series = $seriesName
    })
}

if ($jobs.Count -eq 0) { Say "`nNothing to translate." Yellow; Exit-Script }

# ==============================================================================
function Complete-TranslatedJob($j) {
    $name = $j.Video.Name
    if (-not (Test-Path -LiteralPath $j.Json)) {
        Say "[X] $name : the engine produced no output." Red
        [void]$report.Add([pscustomobject]@{ Name = $name; Lines = 0; Suspects = 0; Status = 'ENGINE FAILED' })
        return
    }

    $res = Get-Content -LiteralPath $j.Json -Encoding UTF8 -Raw | ConvertFrom-Json
    $trList = New-Object System.Collections.ArrayList
    foreach ($b in @($res.blocks)) {
        [void]$trList.Add([pscustomobject]@{ StartMs = [long]$b.start; EndMs = [long]$b.end; Lines = [string[]]@($b.lines) })
    }
    $tr = @($trList.ToArray())
    if ($tr.Count -eq 0) {
        Say "[X] $name : empty translation." Red
        [void]$report.Add([pscustomobject]@{ Name = $name; Lines = 0; Suspects = 0; Status = 'EMPTY' })
        return
    }
    if ($BalanceLines) { $tr = @(Format-BalancedBlocks $tr) }
    $tr = @(Repair-MicroOverlaps $tr)

    $sus = @($res.suspects)
    if ($sus.Count -gt 0) {
        $rep = New-Object System.Collections.ArrayList
        [void]$rep.Add("# $name : lines to check. Real mistakes go to Dictionaries\Fixes.txt as wrong=right.")
        foreach ($s in $sus) {
            [void]$rep.Add(('{0} | EN: {1} | HE: {2} | {3}' -f (Format-SrtTime ([long]$s.time)), $s.en, $s.he, $s.why))
        }
        Set-Content -LiteralPath (Join-Path $ReportDir ($j.Video.BaseName + '_suspects.txt')) -Value $rep.ToArray() -Encoding UTF8
    }

    $outFolder = Split-Path -Parent $j.OutVideo
    [System.IO.Directory]::CreateDirectory($outFolder) | Out-Null
    $heSrt = Join-Path $WorkDir ($j.Name + '_he.srt')
    Write-HebrewSrt $tr $heSrt
    if ($SaveSrt) {
        $srtDir = Join-Path $outFolder 'SRT'
        [System.IO.Directory]::CreateDirectory($srtDir) | Out-Null
        Copy-Item -LiteralPath $heSrt -Destination (Join-Path $srtDir ($j.Video.BaseName + '.srt')) -Force
    }

    $ok = Invoke-Mux $j.Video $j.Tracks $j.SelectedId $heSrt $j.OutVideo
    if ($ok) { Say "  [v] $name -> Output\$($j.Video.BaseName).mkv" Green }
    [void]$report.Add([pscustomobject]@{
        Name = $name; Lines = $tr.Count; Suspects = $sus.Count
        Status = $(if ($ok) { 'OK' } else { 'MUX FAILED' })
    })
    Remove-Item -LiteralPath $heSrt -Force -ErrorAction SilentlyContinue
}\n\n$processedJobs = @{}

$processedJobs = @{}

# 3. RUN THE LOCAL ENGINE ONCE FOR ALL EPISODES (model loads once)
# ==============================================================================
$manifestPath = Join-Path $WorkDir 'manifest.json'
$manifest = [ordered]@{
    settings = [ordered]@{
        model_dir    = $ModelDir
        model_type   = 'nllb'
        source_lang  = 'eng_Latn'
        target_lang  = 'heb_Hebr'
        device       = $EngineDevice
        beam_size    = $BeamSize
        batch_tokens = $BatchTokens
        max_decoding_length = 384
        idioms_file  = (Join-Path $DictDir 'Idioms.txt')
        fixes_file   = (Join-Path $DictDir 'Fixes.txt')
    }
    jobs = @($jobs.ToArray())
}
$manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

Say "`n======================================================================" DarkCyan
Say "  TRANSLATING $($jobs.Count) EPISODE(S) VIA LOCAL ENGINE" Cyan
Say "======================================================================" DarkCyan
$pyLog = Join-Path $LogDir ('engine_' + (Get-Date -Format 'HHmmss') + '.txt')
& $PythonExe $LocalScript $manifestPath 2>&1 | ForEach-Object {
    $line = [string]$_
    if ($line -match '^@@JOB_DONE:(\d+)@@$') {
        $doneIndex = [int]$Matches[1] - 1
        if ($doneIndex -ge 0 -and $doneIndex -lt $jobInfo.Count) {
            $doneJob = $jobInfo[$doneIndex]
            if (-not $processedJobs.ContainsKey($doneJob.Name)) {
                Complete-TranslatedJob $doneJob
                $processedJobs[$doneJob.Name] = $true
            }
        }
        return
    }
    $col = if ($line -match '\[X\]') { 'Red' }
           elseif ($line -match '\[!\]') { 'Yellow' }
           elseif ($line -match '\[\d+/\d+\]') { 'Green' }
           elseif ($line -match '\[i\]') { 'Cyan' }
           else { 'Gray' }
    Write-Host $line -ForegroundColor $col
    Add-Content -LiteralPath $pyLog -Value $line -Encoding UTF8
}
$engineCode = $LASTEXITCODE
Write-AppLog "Engine exit code: $engineCode (full output: $pyLog)"

# Fallback: record jobs that failed before producing a completion event.
foreach ($j in $jobInfo) {
    if (-not $processedJobs.ContainsKey($j.Name)) {
        Complete-TranslatedJob $j
        $processedJobs[$j.Name] = $true
    }
}

# ==============================================================================
# ==============================================================================\n# 4. PER-EPISODE OUTPUT: run as soon as Python finishes each episode\n# ==============================================================================\n# 5. DICTIONARY REPORTS & SUMMARY + CLEANUP
# ==============================================================================
foreach ($sName in $phraseCounts.Keys) {
    Write-PhraseReport $phraseCounts[$sName] (Join-Path $ReportDir ($sName + '_phrases.txt'))
}

Say "`n==================== SUMMARY ====================" Cyan
foreach ($r in $report) {
    $col = if ($r.Status -eq 'OK') { 'Green' } else { 'Red' }
    Say ('  {0} | {1} | {2} lines | {3} to check' -f $r.Name, $r.Status, $r.Lines, $r.Suspects) $col
}
Say "Lines to check and new names: $ReportDir" Magenta
Say "Frequent phrases (for Idioms.txt): $ReportDir" Magenta

Get-ChildItem -LiteralPath $WorkDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
Exit-Script 0
) {
        $doneIndex = [int]$Matches[1] - 1
        if ($doneIndex -ge 0 -and $doneIndex -lt $jobInfo.Count) {
            $doneJob = $jobInfo[$doneIndex]
            if (-not $processedJobs.ContainsKey($doneJob.Name)) {
                Complete-TranslatedJob $doneJob
                $processedJobs[$doneJob.Name] = $true
            }
        }
        return
    }
    $col = if ($line -match '\[X\]') { 'Red' }
           elseif ($line -match '\[!\]') { 'Yellow' }
           elseif ($line -match '\[\d+/\d+\]') { 'Green' }
           elseif ($line -match '\[i\]') { 'Cyan' }
           else { 'Gray' }
    Write-Host $line -ForegroundColor $col
    Add-Content -LiteralPath $pyLog -Value $line -Encoding UTF8
}
$engineCode = $LASTEXITCODE
Write-AppLog "Engine exit code: $engineCode (full output: $pyLog)"

# ==============================================================================
# ==============================================================================\n# 4. PER-EPISODE OUTPUT: run as soon as Python finishes each episode\n# ==============================================================================\nfunction Complete-TranslatedJob($j) {
    $name = $j.Video.Name
    if (-not (Test-Path -LiteralPath $j.Json)) {
        Say "[X] $name : the engine produced no output." Red
        [void]$report.Add([pscustomobject]@{ Name = $name; Lines = 0; Suspects = 0; Status = 'ENGINE FAILED' })
        continue
    }

    $res = Get-Content -LiteralPath $j.Json -Encoding UTF8 -Raw | ConvertFrom-Json
    $trList = New-Object System.Collections.ArrayList
    foreach ($b in @($res.blocks)) {
        [void]$trList.Add([pscustomobject]@{ StartMs = [long]$b.start; EndMs = [long]$b.end; Lines = [string[]]@($b.lines) })
    }
    $tr = @($trList.ToArray())
    if ($tr.Count -eq 0) {
        Say "[X] $name : empty translation." Red
        [void]$report.Add([pscustomobject]@{ Name = $name; Lines = 0; Suspects = 0; Status = 'EMPTY' })
        continue
    }
    if ($BalanceLines) { $tr = @(Format-BalancedBlocks $tr) }
    $tr = @(Repair-MicroOverlaps $tr)

    $sus = @($res.suspects)
    if ($sus.Count -gt 0) {
        $rep = New-Object System.Collections.ArrayList
        [void]$rep.Add("# $name : lines to check. Real mistakes go to Dictionaries\Fixes.txt as wrong=right.")
        foreach ($s in $sus) {
            [void]$rep.Add(('{0} | EN: {1} | HE: {2} | {3}' -f (Format-SrtTime ([long]$s.time)), $s.en, $s.he, $s.why))
        }
        Set-Content -LiteralPath (Join-Path $ReportDir ($j.Video.BaseName + '_suspects.txt')) -Value $rep.ToArray() -Encoding UTF8
    }

    $outFolder = Split-Path -Parent $j.OutVideo
    [System.IO.Directory]::CreateDirectory($outFolder) | Out-Null
    $heSrt = Join-Path $WorkDir ($j.Name + '_he.srt')
    Write-HebrewSrt $tr $heSrt
    if ($SaveSrt) {
        $srtDir = Join-Path $outFolder 'SRT'
        [System.IO.Directory]::CreateDirectory($srtDir) | Out-Null
        Copy-Item -LiteralPath $heSrt -Destination (Join-Path $srtDir ($j.Video.BaseName + '.srt')) -Force
    }

    $ok = Invoke-Mux $j.Video $j.Tracks $j.SelectedId $heSrt $j.OutVideo
    if ($ok) { Say "  [v] $name -> Output\$($j.Video.BaseName).mkv" Green }
    [void]$report.Add([pscustomobject]@{
        Name = $name; Lines = $tr.Count; Suspects = $sus.Count
        Status = $(if ($ok) { 'OK' } else { 'MUX FAILED' })
    })
    Remove-Item -LiteralPath $heSrt -Force -ErrorAction SilentlyContinue
}\n\n$processedJobs = @{}\n# 5. DICTIONARY REPORTS & SUMMARY + CLEANUP
# ==============================================================================
foreach ($sName in $phraseCounts.Keys) {
    Write-PhraseReport $phraseCounts[$sName] (Join-Path $ReportDir ($sName + '_phrases.txt'))
}

Say "`n==================== SUMMARY ====================" Cyan
foreach ($r in $report) {
    $col = if ($r.Status -eq 'OK') { 'Green' } else { 'Red' }
    Say ('  {0} | {1} | {2} lines | {3} to check' -f $r.Name, $r.Status, $r.Lines, $r.Suspects) $col
}
Say "Lines to check and new names: $ReportDir" Magenta
Say "Frequent phrases (for Idioms.txt): $ReportDir" Magenta

Get-ChildItem -LiteralPath $WorkDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
Exit-Script 0
