﻿# =====================================================================
#  YT MP3 v4.0.2 - convertisseur YouTube vers MP3 (usage personnel)
#  Moteur : yt-dlp + ffmpeg + deno, installés automatiquement dans .\outils
# =====================================================================

$ErrorActionPreference = 'Stop'
$AppVersion = '4.7.0'   # à incrémenter à chaque évolution (voir CHANGELOG dans l'interface)
# Dossier de l'application : celui du script (version installée) ou celui du .bat (version portable)
$Root = $PSScriptRoot
if ($env:YTMP3_DIR) { $Root = $env:YTMP3_DIR.TrimEnd('\', '/') }
$Bin      = Join-Path $Root 'outils'
$Installed = Test-Path -LiteralPath (Join-Path $Root 'installe.txt')
# « silencieux » : relance demandée depuis la fenêtre déjà ouverte (lien ytmp3://), pas de nouvelle fenêtre
$Silent = @($args) -contains 'silencieux'
# Délai d'inactivité avant arrêt automatique (fenêtre fermée sans prévenir)
$IdleSeconds = 3600   # fenêtre muette (endormie par Windows / Edge) : on attend 1 h avant de s'arrêter
# Dépôt GitHub d'où viennent les mises à jour
$UpdateBase = 'https://raw.githubusercontent.com/Guils78440/yt-mp3/main'
if ($env:YTMP3_BASE) { $UpdateBase = $env:YTMP3_BASE.TrimEnd('/') }
# L'API GitHub donne toujours la dernière version déposée (raw.githubusercontent.com garde ~5 min de cache)
$UpdateApi = 'https://api.github.com/repos/Guils78440/yt-mp3/contents'
if ($env:YTMP3_BASE) { $UpdateApi = '' }
if ($env:YTMP3_API) { $UpdateApi = $env:YTMP3_API.TrimEnd('/') }
$SelfPath = $PSCommandPath   # vide en version portable (.bat)
if ($env:YTMP3_IDLE_SEC) { $IdleSeconds = [int]$env:YTMP3_IDLE_SEC }
# Version installée : les MP3 vont par défaut dans « Musique\YT MP3 »
$DefaultOut = Join-Path $Root 'MP3'
if ($Installed) {
    $music = [Environment]::GetFolderPath('MyMusic')
    if ($music) { $DefaultOut = Join-Path $music 'YT MP3' }
}
$Data     = Join-Path $Bin 'data'
$HistFile = Join-Path $Data 'historique.json'
$SettingsFile = Join-Path $Data 'parametres.json'
$VersionFile  = Join-Path $Data 'version.txt'
$Port     = 8765   # port préféré ; un autre est choisi s'il est occupé (voir « Instance unique »)
$Url      = "http://127.0.0.1:$Port/"
$YtDlp    = Join-Path $Bin 'yt-dlp.exe'
$Ffmpeg   = Join-Path $Bin 'ffmpeg.exe'
$Deno     = Join-Path $Bin 'deno.exe'
$PyDir    = Join-Path $Bin 'python'
$PyExe    = Join-Path $PyDir 'python.exe'
$SepMarker = Join-Path $PyDir 'demucs-ok.txt'
$SepStepFile = Join-Path $Bin 'data\separation-etape.txt'
$GpuMarker = Join-Path $PyDir 'gpu-ok.txt'     # PyTorch CUDA installé et carte NVIDIA reconnue
$TorchCuda = 'https://download.pytorch.org/whl/cu124'
# Carte NVIDIA présente ? (seules les cartes NVIDIA accélèrent Demucs de façon fiable)
$script:gpuName = ''
try {
    $script:gpuName = [string](@(Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -match 'NVIDIA' } | ForEach-Object { $_.Name }) | Select-Object -First 1)
} catch {}
if ($env:YTMP3_FAKE_GPU) { $script:gpuName = $env:YTMP3_FAKE_GPU }

foreach ($d in @($Bin, $Data)) {
    if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d) }
}

# ---------- Paramètres ----------
# Sources de recherche (ordre d'affichage dans « Tout »)
$SourceNames = [ordered]@{ ytmusic = 'YouTube Music'; youtube = 'YouTube'; soundcloud = 'SoundCloud' }
$script:settings = [PSCustomObject]@{ outDir = $DefaultOut; cookies = 'aucun'; quality = 'auto'; normalize = $true; trim = $true; clean = $true; sources = @('ytmusic', 'youtube', 'soundcloud'); remote = $false; remoteKey = '' }
if (Test-Path -LiteralPath $SettingsFile) {
    try {
        $s = Get-Content -LiteralPath $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($s.outDir) { $script:settings.outDir = [string]$s.outDir }
        if ($s.cookies -eq 'firefox') { $script:settings.cookies = 'firefox' }
        if (@('auto', '192', '320') -contains [string]$s.quality) { $script:settings.quality = [string]$s.quality }
        if ($null -ne $s.normalize) { $script:settings.normalize = [bool]$s.normalize }
        if ($null -ne $s.trim) { $script:settings.trim = [bool]$s.trim }
        if ($null -ne $s.clean) { $script:settings.clean = [bool]$s.clean }
        if ($null -ne $s.sources) { $script:settings.sources = @(@($s.sources) | Where-Object { $SourceNames.Contains([string]$_) }) }
        if ($null -ne $s.remote) { $script:settings.remote = [bool]$s.remote }
        if ($s.remoteKey -match '^[A-Za-z0-9]{8,32}$') { $script:settings.remoteKey = [string]$s.remoteKey }
    } catch {}
}
function Save-Settings {
    ConvertTo-Json -InputObject $script:settings | Set-Content -LiteralPath $SettingsFile -Encoding UTF8
}
function Get-Out {
    $d = $script:settings.outDir
    if (-not $d) { $d = $DefaultOut }
    if (-not (Test-Path -LiteralPath $d)) { try { [void](New-Item -ItemType Directory -Path $d -Force) } catch {} }
    return $d
}
[void](Get-Out)
# Journal du moteur : démarrage, arrêts et erreurs imprévues (pour comprendre un plantage après coup)
function Write-Log([string]$msg) {
    try {
        $lf = Join-Path $Data 'moteur.log'
        if ((Test-Path -LiteralPath $lf) -and (Get-Item -LiteralPath $lf).Length -gt 300KB) { Move-Item -LiteralPath $lf -Destination ($lf + '.ancien') -Force }
        Add-Content -LiteralPath $lf -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $msg) -Encoding UTF8
    } catch {}
}
$script:logSeen = @{}
function Write-LogOnce([string]$key, $e) {
    $m = Format-Err $e; $k = $key + $m
    if ($script:logSeen[$k] -and ((Get-Date) - $script:logSeen[$k]).TotalSeconds -lt 60) { return }
    $script:logSeen[$k] = Get-Date; Write-Log "Erreur dans $key : $m"
}
function Format-Err($e) { try { return "$($e.Exception.Message) (ligne $($e.InvocationInfo.ScriptLineNumber) : $(([string]$e.InvocationInfo.Line).Trim()))" } catch { return [string]$e } }

# yt-dlp trouve ffmpeg et deno (nécessaire pour YouTube) via le PATH
$env:PATH = "$Bin;$env:PATH"
$env:TORCH_HOME = Join-Path $Bin 'modeles'   # modèle de séparation rangé avec les outils

function Open-Window {
    if ($Silent) { return }
    try { Start-Process 'msedge.exe' -ArgumentList "--app=$Url", '--window-size=1000,800' -ErrorAction Stop }
    catch { try { Start-Process $Url } catch {} }
}

# La fenêtre YT MP3 est-elle encore ouverte ? (titre « YT MP3 » ou « … — YT MP3 », même réduite ou endormie par Edge)
function Test-AppWindow {
    try {
        if (-not ('YtMp3Win' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System; using System.Text; using System.Runtime.InteropServices;
public static class YtMp3Win {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    public static bool Find() {
        bool found = false;
        EnumWindows(delegate (IntPtr h, IntPtr l) {
            if (!IsWindowVisible(h)) return true;
            StringBuilder sb = new StringBuilder(512); GetWindowText(h, sb, 512);
            string t = sb.ToString();
            if (t == "YT MP3" || t.EndsWith(" \u2014 YT MP3")) { found = true; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
        }
        return [YtMp3Win]::Find()
    } catch { Write-LogOnce 'recherche de la fenêtre' $_; return $false }
}

function Show-Error([string]$msg) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show($msg, 'YT MP3', 'OK', 'Error')
    } catch { Write-Host $msg }
}

# ---------- Instance unique ----------
# Simple écoute TCP sur 127.0.0.1 : contrairement à HttpListener, aucun droit administrateur n'est nécessaire
# Pour chaque port de 8765 à 8780 : si YT MP3 y tourne déjà, on rouvre sa fenêtre ;
# s'il est libre, on le prend ; s'il est occupé par un autre programme, on passe au suivant.
$listener = $null
function Start-Listen([int]$p) {
    try {
        $l = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $p)
        $l.ExclusiveAddressUse = $true
        $l.Start()
        return $l
    } catch { return $null }
}
$script:replaced = $false
foreach ($p in 8765..8780) {
    $Url = "http://127.0.0.1:$p/"
    try {
        $r = Invoke-RestMethod -Uri ($Url + 'api/state') -TimeoutSec 4
        if ($r.appVersion) { Open-Window; exit }
    } catch {}
    $listener = Start-Listen $p
    if (-not $listener) {
        # Port occupé sans réponse : si c'est un ancien moteur YT MP3 bloqué, on l'arrête et on reprend sa place
        # (sinon la fenêtre déjà ouverte, qui appelle ce port, ne retrouverait jamais le nouveau moteur)
        try {
            $own = @(Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction Stop)[0].OwningProcess
            $cmd = [string](Get-CimInstance Win32_Process -Filter "ProcessId=$own" -ErrorAction Stop).CommandLine
            if ($own -ne $PID -and $cmd -match 'yt-mp3\.ps1|YTMP3') {
                Stop-Process -Id $own -Force -ErrorAction Stop
                $script:replaced = $true
                for ($k = 0; $k -lt 20 -and -not $listener; $k++) { Start-Sleep -Milliseconds 250; $listener = Start-Listen $p }
            }
        } catch {}
    }
    if ($listener) { $Port = $p; break }
}
if (-not $listener) {
    Show-Error "Impossible de démarrer YT MP3 : aucun port libre entre 8765 et 8780.`n`nRedémarre le PC puis relance l'application."
    exit
}

# =====================================================================
#  Interface
# =====================================================================
$Html = @'
<!doctype html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>YT MP3</title>
<link rel="icon" type="image/png" sizes="256x256" href="/icon.png">
<link rel="icon" type="image/png" sizes="32x32" href="/favicon.ico">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Bricolage+Grotesque:opsz,wght@12..96,500;12..96,700&family=Instrument+Sans:wght@400;500;600&family=JetBrains+Mono:wght@500&display=swap">
<style>
:root{
  --bg:#0c0b10; --panel:#16141c; --panel2:#1e1b26; --line:#2b2835; --line2:#30354300;
  --text:#f2f0f5; --muted:#a09cab; --faint:#7a7587;
  --a1:#ff4d79; --a2:#9b7bff; --ok:#4fd6a5; --err:#ff7a7a; --warn:#ffb454;
  --grad:var(--a1); --ink:#14060b;
  --r:16px;
  --f-display:'Bricolage Grotesque','Segoe UI Variable Display','Segoe UI',system-ui,sans-serif;
  --f-body:'Instrument Sans','Segoe UI Variable Text','Segoe UI',system-ui,sans-serif;
  --f-mono:'JetBrains Mono',Consolas,'Cascadia Mono',monospace;
}
*{box-sizing:border-box}
html,body{margin:0;height:100%}
body{
  background:
    radial-gradient(900px 420px at 15% -10%, #ff4d791c, transparent 60%),
    radial-gradient(800px 420px at 95% 0%, #9b7bff1f, transparent 60%),
    var(--bg);
  background-attachment:fixed;
  color:var(--text);
  font:15px/1.45 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif;
  -webkit-font-smoothing:antialiased;
}
button{font:inherit;color:inherit;cursor:pointer;border:0;background:none}
svg{width:18px;height:18px;flex:none}
main{max-width:880px;margin:0 auto;padding:26px 24px 60px}

/* ---- En-tête ---- */
header{display:flex;align-items:center;gap:14px;margin-bottom:22px}
.logo{width:42px;height:42px;border-radius:12px;background:var(--grad);display:grid;place-items:center;box-shadow:0 8px 24px #ff4d7940}
.logo svg{width:22px;height:22px;color:#fff}
.brand h1{margin:0;font:600 20px/1.1 "Segoe UI Variable Display","Segoe UI",system-ui;letter-spacing:.2px}
.ver{font:500 11.5px "Segoe UI",system-ui;color:var(--muted);background:var(--panel2);border:1px solid var(--line);border-radius:6px;padding:2px 7px;vertical-align:3px;margin-left:4px;cursor:pointer}
.ver:hover{color:var(--text)}
.newver{font:600 11.5px "Segoe UI",system-ui;color:#fff;background:var(--grad);border-radius:6px;padding:3px 8px;vertical-align:3px;margin-left:6px;cursor:pointer;box-shadow:0 4px 14px #ff4d7940}
.updst{display:flex;align-items:center;gap:10px;font-size:14px;margin-bottom:14px}
.box.dlg{text-align:left;width:min(460px,92vw)}
.dlg h3{margin:14px 0 4px}
.dlg-ic{width:44px;height:44px;border-radius:12px;background:var(--grad);display:grid;place-items:center;color:#fff;box-shadow:0 8px 24px #ff4d7940}
.dlg-ic.warn{background:linear-gradient(135deg,#f59e0b,#ef4444);box-shadow:0 8px 24px #f59e0b40}
.dlg-choice .lnk.danger{color:var(--err)}
.dlg-ic svg{width:22px;height:22px}
.dlg-notes{margin:14px 0 0;padding-left:20px;color:var(--text);font-size:14px;display:flex;flex-direction:column;gap:6px}
.dlg-notes:empty{display:none}
.dlg-btns{display:flex;justify-content:flex-end;align-items:center;gap:10px;margin-top:22px}
.box.dlg .dlg-btns .go{margin:0}
.box.dlg p{margin:0}
.updst .spin{width:18px;height:18px;border-width:2px;margin:0}
.log{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:14px}
.log li{display:flex;gap:14px}
.log .v{flex:none;width:52px;font-weight:600;font-size:13.5px}
.log .v small{display:block;font-weight:400;color:var(--faint);font-size:11.5px;margin-top:2px}
.log ul{margin:0;padding-left:18px;color:var(--muted);font-size:13.5px}
.log li.cur .v{color:var(--a1)}
.brand p{margin:3px 0 0;color:var(--muted);font-size:13px}
header .sp{flex:1}
.btn-ghost{display:flex;align-items:center;gap:8px;padding:9px 14px;border-radius:10px;background:var(--panel2);border:1px solid var(--line);font-size:14px;transition:.15s}
.btn-ghost:hover{border-color:#3a4050;background:#20232d}

/* ---- Zone de saisie ---- */
.hero{background:var(--panel);border:1px solid var(--line);border-radius:18px;padding:18px;position:relative;transition:.2s}
.hero.drag{border-color:var(--a1);box-shadow:0 0 0 4px #ff4d7922}
.field{display:flex;align-items:center;gap:10px;background:var(--bg);border:1px solid var(--line);border-radius:12px;padding:0 6px 0 14px;transition:.15s}
.field:focus-within{border-color:#ff4d7999;box-shadow:0 0 0 3px #ff4d791f}
.field svg{color:var(--faint)}
.field input{flex:1;min-width:0;background:none;border:0;outline:0;color:var(--text);font:inherit;font-size:15.5px;padding:15px 0}
.field input::placeholder{color:var(--faint)}
.paste{display:flex;align-items:center;gap:6px;padding:8px 12px;border-radius:9px;color:var(--muted);font-size:13.5px}
.paste:hover{background:var(--panel2);color:var(--text)}
.row{display:flex;align-items:center;gap:14px;margin-top:14px;flex-wrap:wrap}
.lbl{color:var(--muted);font-size:13px}
.seg{display:inline-flex;background:var(--bg);border:1px solid var(--line);border-radius:10px;padding:3px}
.seg button{padding:7px 14px;border-radius:7px;font-size:13.5px;color:var(--muted);transition:.15s}
.seg button.on{background:var(--panel2);color:var(--text);box-shadow:inset 0 0 0 1px var(--line)}
.seg small{opacity:.6;margin-left:4px;font-size:11.5px}
.row .sp{flex:1}
.auto-q{display:flex;align-items:center;gap:8px;color:var(--muted);font-size:13.5px}
.auto-q svg{color:var(--a1)}
.tag.src{color:var(--text);border-color:#3a4050}
.go{display:flex;align-items:center;gap:9px;padding:12px 22px;border-radius:11px;background:var(--grad);color:#fff;font-weight:600;font-size:15px;box-shadow:0 8px 22px #ff4d7935;transition:.15s}
.go:hover{filter:brightness(1.08);transform:translateY(-1px)}
.go:disabled{opacity:.45;transform:none;cursor:default}
.hint{margin:12px 2px 0;color:var(--faint);font-size:12.5px}
.hint kbd{font:11.5px "Segoe UI",system-ui;background:var(--panel2);border:1px solid var(--line);border-radius:5px;padding:1px 6px;color:var(--muted)}

/* ---- Sections ---- */
section{margin-top:28px}
.sh{display:flex;align-items:center;gap:10px;margin:0 2px 12px}
.sh h2{margin:0;font-size:12px;font-weight:600;letter-spacing:1.2px;text-transform:uppercase;color:var(--muted)}
.sh .count{font-size:12px;color:var(--faint)}
.sh .sp{flex:1}
.search{display:flex;align-items:center;gap:8px;background:var(--panel);border:1px solid var(--line);border-radius:9px;padding:0 10px;width:230px}
.search svg{width:15px;height:15px;color:var(--faint)}
.search input{background:none;border:0;outline:0;color:var(--text);font:inherit;font-size:13.5px;padding:7px 0;width:100%}

/* ---- Cartes ---- */
.list{display:flex;flex-direction:column;gap:8px}
.item{display:flex;align-items:center;gap:14px;background:var(--panel);border:1px solid var(--line);border-radius:var(--r);padding:10px 12px 10px 10px;transition:.15s}
.lib .item:hover{background:#171a22;border-color:#2f3442}
.thumb{width:104px;height:58px;border-radius:9px;background:var(--panel2) center/cover no-repeat;flex:none;position:relative;overflow:hidden}
.thumb .ph{position:absolute;inset:0;display:grid;place-items:center;color:var(--faint)}
.thumb .dur{position:absolute;right:5px;bottom:5px;background:#000c;font-size:11px;padding:1px 5px;border-radius:4px}
.thumb .play{position:absolute;inset:0;display:grid;place-items:center;background:#0008;opacity:0;transition:.15s}
.thumb .play svg{width:24px;height:24px;color:#fff}
.lib .item:hover .play{opacity:1}
.meta{flex:1;min-width:0}
.t{font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.s{color:var(--muted);font-size:13px;margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.s .dot{margin:0 6px;opacity:.5}
.tag{font-size:11px;padding:1px 6px;border-radius:5px;border:1px solid var(--line);color:var(--muted);margin-left:6px}
.bar{height:5px;background:var(--panel2);border-radius:5px;overflow:hidden;margin-top:9px}
.bar>i{display:block;height:100%;width:0;background:var(--grad);border-radius:5px;transition:width .4s}
.bar.ind>i{width:35%!important;animation:ind 1.1s ease-in-out infinite}
@keyframes ind{0%{transform:translateX(-100%)}100%{transform:translateX(300%)}}
.st{font-size:12.5px;color:var(--muted);white-space:nowrap}
.st.err{color:var(--err)}
.acts{display:flex;gap:2px}
.ib{width:34px;height:34px;border-radius:9px;display:grid;place-items:center;color:var(--muted);transition:.15s}
.ib:hover{background:var(--panel2);color:var(--text)}
.ib.del:hover{color:var(--err)}
.ib svg{width:17px;height:17px}
.missing .t{color:var(--faint);text-decoration:line-through}
.empty{text-align:center;padding:38px 20px;border:1px dashed var(--line);border-radius:var(--r);color:var(--faint)}
.empty svg{width:34px;height:34px;margin-bottom:8px;opacity:.6}

/* ---- Résultats de recherche ---- */
.res .item{padding-right:10px}
.add{display:flex;align-items:center;gap:6px;padding:8px 14px;border-radius:9px;background:var(--panel2);border:1px solid var(--line);font-size:13.5px;white-space:nowrap;transition:.15s}
.add:hover{border-color:var(--a1);color:#fff}
.add.done{color:var(--ok);border-color:#34d39955;cursor:default}
.add svg{width:15px;height:15px}
.sk{height:12px;border-radius:6px;background:linear-gradient(90deg,var(--panel2),#232733,var(--panel2));background-size:200% 100%;animation:sk 1.2s linear infinite}
@keyframes sk{to{background-position:-200% 0}}
.stabs{display:flex;gap:6px;flex-wrap:wrap;margin-bottom:4px}
.stabs button{display:flex;align-items:center;gap:7px;padding:7px 12px;border-radius:9px;background:var(--panel);border:1px solid var(--line);font-size:13px;color:var(--muted)}
.stabs button.on{color:var(--text);border-color:#3a4050;background:var(--panel2)}
.stabs small{color:var(--faint);font-size:11.5px}
.stabs i{width:8px;height:8px;border-radius:50%;display:inline-block}
.dot-ytmusic,.b-ytmusic{--c:#ff4d6d}.dot-youtube,.b-youtube{--c:#ff8a3d}.dot-soundcloud,.b-soundcloud{--c:#ff7700}
.dot-ytmusic{background:#ff4d6d}.dot-youtube{background:#e5e7eb}.dot-soundcloud{background:#ff7700}
.badge{font-size:10.5px;font-weight:600;letter-spacing:.3px;padding:1px 6px;border-radius:5px;margin-right:8px;border:1px solid}
.b-ytmusic{color:#ff6b86;border-color:#ff4d6d55;background:#ff4d6d14}
.b-youtube{color:#d1d5db;border-color:#4b5563;background:#ffffff08}
.b-soundcloud{color:#ff9a3d;border-color:#ff770055;background:#ff770014}
.mini-spin{width:11px;height:11px;border-radius:50%;border:2px solid var(--line);border-top-color:var(--a1);animation:sp .8s linear infinite;display:inline-block}
.more{align-self:center;margin-top:6px}

/* ---- Interrupteurs ---- */
.opt{display:flex;align-items:flex-start;gap:14px;padding:14px 0;border-top:1px solid var(--line);cursor:pointer}
.opt:first-of-type{border-top:0;padding-top:4px}
.opt .ot{flex:1}
.opt b{display:block;font-weight:600;font-size:14.5px}
.opt span{display:block;color:var(--muted);font-size:13px;margin-top:3px;max-width:600px}
.sw{flex:none;width:40px;height:23px;border-radius:12px;background:var(--panel2);border:1px solid var(--line);position:relative;transition:.2s;margin-top:2px}
.sw::after{content:"";position:absolute;top:2px;left:2px;width:17px;height:17px;border-radius:50%;background:var(--muted);transition:.2s}
.opt.on .sw{background:var(--grad);border-color:transparent}
.opt.on .sw::after{left:19px;background:#fff}

/* ---- Séparation ---- */
.stems{display:flex;gap:6px;margin-top:7px;flex-wrap:wrap}
.stem{display:flex;align-items:center;gap:6px;padding:4px 10px;border-radius:7px;background:var(--panel2);border:1px solid var(--line);font-size:12.5px;color:var(--text)}
.stem:hover{border-color:var(--a2)}
.stem svg{width:12px;height:12px}
.gpubox{margin-top:14px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;font-size:13.5px;display:flex;flex-direction:column;gap:3px}
.gpubox span{color:var(--muted)}.gpubox.on{border-color:#34d39955}.gpubox.on b{color:var(--ok)}
.sepline{display:flex;align-items:center;gap:10px;margin-top:7px;font-size:12.5px;color:var(--muted)}
.sepline .bar{flex:1;margin:0;max-width:260px}
.sepline.err{color:var(--err)}
.sepst{display:flex;align-items:center;gap:12px;font-size:14px}
.sepst .spin{width:22px;height:22px;border-width:2px;margin:0}
.ok-txt{color:var(--ok)}

/* ---- Lecteur ---- */
body.has-player main{padding-bottom:130px}
body.has-player{--toast-b:112px}
.player{position:fixed;left:0;right:0;bottom:0;z-index:15;display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.25fr) minmax(0,1fr);align-items:center;gap:18px;
  padding:12px 20px;background:#101218ee;backdrop-filter:blur(14px);border-top:1px solid var(--line)}
.player[hidden]{display:none}
.pl-left{display:flex;align-items:center;gap:12px;min-width:0}
.pl-cover{width:56px;height:56px;border-radius:10px;background:var(--panel2) center/cover no-repeat;flex:none;display:grid;place-items:center;color:var(--faint);box-shadow:0 6px 18px #0007}
.pl-meta{min-width:0}
.pl-meta .t{font-size:14.5px}
.pl-center{display:flex;flex-direction:column;align-items:center;gap:6px;min-width:0}
.pl-ctrl{display:flex;align-items:center;gap:6px}
.pl-ctrl .ib.on{color:var(--a1)}
.pl-ctrl .ib small{position:absolute;font-size:9px;font-weight:700;margin:12px 0 0 14px}
.pl-play{width:42px;height:42px;border-radius:50%;background:#fff;color:#0b0c10;display:grid;place-items:center;transition:.15s;margin:0 6px}
.pl-play:hover{transform:scale(1.06)}
.pl-play svg{width:20px;height:20px}
.pl-seek{display:flex;align-items:center;gap:10px;width:100%;font-size:11.5px;color:var(--muted);font-variant-numeric:tabular-nums}
.pl-seek input{flex:1}
.player input[type=range]{-webkit-appearance:none;appearance:none;height:4px;border-radius:4px;background:linear-gradient(90deg,var(--a1) var(--p,0%),#2b303c var(--p,0%));outline:0;cursor:pointer}
.player input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:12px;height:12px;border-radius:50%;background:#fff;opacity:0;transition:.15s}
.player input[type=range]:hover::-webkit-slider-thumb{opacity:1}
.pl-right{display:flex;align-items:center;justify-content:flex-end;gap:8px;min-width:0}
.pl-right #plVol{width:90px}
.seg.mini{padding:2px}
.seg.mini button{padding:4px 9px;font-size:12px}
.seg.mini button:disabled{opacity:.3;cursor:default}
.ib.fade{width:auto;padding:0 10px;font-size:12px;gap:6px;display:flex;align-items:center}
.ib.fade.on{color:var(--a1);background:#ff4d7914}
/* Titre en cours dans la bibliothèque */
.item.playing{border-color:#ff4d7966;background:linear-gradient(90deg,#ff4d7910,transparent 60%),var(--panel)}
.item.playing .t{color:#fff}
.eq{position:absolute;inset:0;display:flex;align-items:flex-end;justify-content:center;gap:3px;padding-bottom:16px;background:#0009}
.eq i{width:4px;background:var(--a1);border-radius:2px;animation:eq .9s ease-in-out infinite}
.eq i:nth-child(2){animation-delay:-.3s}.eq i:nth-child(3){animation-delay:-.6s}
.eq.paused i{animation-play-state:paused}
@keyframes eq{0%,100%{height:6px}50%{height:22px}}
@media (max-width:820px){.player{grid-template-columns:1fr auto;}.pl-right{display:none}}

/* ---- Mode DJ ---- */
body.dj-mode main,body.mx-mode main{max-width:1240px}
body.dj-mode .player{display:none}
body.dj-mode main{padding-bottom:60px}
.dj{display:grid;grid-template-columns:1fr 1fr;gap:14px}
.deck{background:var(--panel);border:1px solid var(--line);border-radius:18px;padding:14px;display:flex;flex-direction:column;gap:10px;min-width:0;--dc:var(--a1)}
#deckB{--dc:var(--a2)}
.deck.on{border-color:color-mix(in srgb,var(--dc) 55%,transparent);box-shadow:0 0 0 1px color-mix(in srgb,var(--dc) 25%,transparent),0 10px 30px #0006}
/* ---------- Mix : platines compactes, table de mix centrale, pads (style logiciel DJ) ---------- */
body.dj-mode main{max-width:1360px}
.vwaves{display:flex;flex-direction:column;gap:4px;background:#07080b;border:1px solid var(--line);border-radius:14px;padding:6px;margin-bottom:12px;position:relative}
.vwaves canvas{width:100%;height:58px;display:block;border-radius:8px;background:#0b0c11}
.dj{display:grid;grid-template-columns:1fr 1fr;gap:6px}
.deck{display:grid;grid-template-columns:1fr 104px;gap:10px;padding:12px;border-radius:16px;align-items:start}
#deckB{grid-template-columns:104px 1fr}
#deckB .dk-strip{order:-1}
.dk-main{display:flex;flex-direction:column;gap:9px;min-width:0}
.deck .dk-cover{width:44px;height:44px;border-radius:8px}
.dk-wave{height:36px}
.dk-time{margin-top:-6px}
.dk-mid{display:flex;align-items:center;gap:14px;justify-content:center}
#deckB .dk-mid{flex-direction:row-reverse}
.jog{position:relative;width:176px;height:176px;flex:none}
.jog-prog{position:absolute;inset:0;border-radius:50%;background:conic-gradient(var(--dc) var(--p,0%),#20232b 0);
  -webkit-mask:radial-gradient(circle,transparent 0 83px,#000 84px);mask:radial-gradient(circle,transparent 0 83px,#000 84px)}
.jog-plate{position:absolute;inset:9px;border-radius:50%;cursor:grab;touch-action:none;
  background:radial-gradient(circle,#1b1d23 0 46%,#101116 47% 49%,#1d2027 50%),repeating-conic-gradient(#2a2d35 0 2deg,#1a1c22 2deg 6deg);
  box-shadow:inset 0 0 0 2px #2c3039,inset 0 0 22px #000,0 6px 18px #000a}
.jog-plate:active{cursor:grabbing}
.jog-plate::before{content:'';position:absolute;inset:8px;border-radius:50%;background:radial-gradient(circle at 35% 30%,#ffffff12,transparent 55%);pointer-events:none}
.jog-cover{position:absolute;left:50%;top:50%;width:92px;height:92px;margin:-46px 0 0 -46px;border-radius:50%;overflow:hidden;
  background-image:var(--lbl,none),linear-gradient(135deg,var(--dc),#9b7bff 60%,#1e1b4b);background-size:cover;background-position:center;box-shadow:0 0 0 3px #0b0c10,0 0 0 4px #2c3039}
.jog-cover i{position:absolute;left:0;right:0;top:50%;margin-top:-6px;text-align:center;font-style:normal;font-size:9px;font-weight:800;letter-spacing:1px;color:#fff;text-shadow:0 1px 2px #000;padding:0 8px}
.jog-mark{position:absolute;left:50%;top:4px;width:4px;height:22px;margin-left:-2px;border-radius:3px;background:var(--dc);box-shadow:0 0 10px var(--dc)}
.jog-info{position:absolute;left:0;right:0;bottom:-2px;text-align:center;pointer-events:none}
.jog-info b{font-size:12px;font-variant-numeric:tabular-nums;background:#0b0c10d0;padding:1px 7px;border-radius:6px}
.deck.on .jog-plate{box-shadow:inset 0 0 0 2px #2c3039,inset 0 0 22px #000,0 0 20px color-mix(in srgb,var(--dc) 35%,transparent)}
.dk-pitchcol{display:flex;flex-direction:column;align-items:center;gap:8px}
.tt-pitch{display:flex;flex-direction:column;align-items:center;gap:4px;font-size:9px;font-weight:800;letter-spacing:1px;color:#a1a1aa}
.tt-slot,.vf-slot{position:relative;width:22px;height:120px;border-radius:5px;background:#0d0e12;box-shadow:inset 0 2px 5px #000,0 1px 0 #ffffff12;cursor:ns-resize;touch-action:none}
.tt-slot::before,.vf-slot::before{content:'';position:absolute;left:50%;top:6px;bottom:6px;width:2px;margin-left:-1px;background:#000}
.tt-slot::after{content:'';position:absolute;left:-5px;right:-5px;top:50%;height:1px;background:#71717a}
.tt-knob,.vf-knob{position:absolute;left:-4px;width:30px;height:16px;margin-top:-8px;border-radius:3px;top:50%;
  background:linear-gradient(180deg,#d4d4d8,#71717a 45%,#a1a1aa 55%,#52525b);box-shadow:0 2px 4px #000b;pointer-events:none}
.tt-knob::after,.vf-knob::after{content:'';position:absolute;left:3px;right:3px;top:7px;height:2px;background:var(--dc)}
.tt-pv{font-family:'Courier New',monospace;font-size:11px;color:#e4e4e7}
.dk-pitchcol .dk-sync{height:30px;width:56px}
.hid{display:none!important}
/* Pads en caoutchouc */
.dk-padbar{display:flex;align-items:center;gap:8px}
.dk-padbar .seg button{padding:5px 10px;font-size:11.5px;letter-spacing:.5px;font-weight:700}
.dk-pads{display:grid;grid-template-columns:repeat(4,1fr);gap:7px}
.pad,.dk-pads .dk-hot,.dk-pads .dk-loop{height:44px;width:auto;border-radius:9px;border:0;font-weight:800;font-size:11px;letter-spacing:.4px;color:#cfd2da;
  background:radial-gradient(120% 90% at 50% 15%,#3a3e48,#23262d 60%,#1b1d23);box-shadow:inset 0 1px 0 #ffffff1c,inset 0 -3px 0 #0006,0 2px 0 #0b0c10,0 4px 8px #0007;
  transition:transform .05s,box-shadow .15s,background .15s;user-select:none;touch-action:none;position:relative;overflow:hidden;padding:0 4px;white-space:nowrap;text-overflow:ellipsis}
.pad:active,.pad.on,.dk-pads .dk-hot:active,.dk-pads .dk-loop:active{transform:translateY(2px);box-shadow:inset 0 1px 0 #ffffff14,inset 0 -1px 0 #0006,0 0 0 #0b0c10}
.pad::before,.dk-pads .dk-hot::before,.dk-pads .dk-loop::before{content:'';position:absolute;left:8px;right:8px;top:5px;height:3px;border-radius:2px;background:var(--pc,#3a3e48);opacity:.55}
.pad.on,.dk-pads .dk-hot.set,.dk-pads .dk-loop.on{color:#0b0c10;background:radial-gradient(120% 90% at 50% 15%,color-mix(in srgb,var(--pc) 75%,#fff),var(--pc) 70%);box-shadow:0 0 16px color-mix(in srgb,var(--pc) 60%,transparent),inset 0 -3px 0 #0004}
.dk-pads .dk-hot{--pc:var(--hc)}.dk-pads .dk-loop{--pc:#22c55e}
.dk-pads .dk-hot.set::before,.dk-pads .dk-loop.on::before,.pad.on::before{opacity:0}
.pad small{display:block;font-size:9px;font-weight:600;opacity:.7;letter-spacing:0}
.dk-pads .dk-cl.set:not(.on){color:var(--pc)}.dk-pads .dk-cl.set:not(.on)::before{opacity:1}
/* Table de mix : une tranche par platine, au centre */
.smpbanks{grid-column:1/-1;display:flex;gap:5px;flex-wrap:wrap}
.smpbanks button{padding:4px 9px;border-radius:7px;font-size:10.5px;font-weight:800;letter-spacing:.5px;color:var(--muted);background:var(--panel2);border:1px solid var(--line)}
.smpbanks button.on{color:#fff;border-color:#4b5060}
.smpbanks [data-bankadd]{margin-left:auto;color:#a3e635}
.smpbanks [data-packimp]{color:#fbbf24}
.smpbanks [data-voixrec]{color:#f87171}
.vxtxt{width:100%;box-sizing:border-box;margin-top:12px;background:var(--panel2,#1e1b26);border:1px solid var(--line);border-radius:10px;color:inherit;font:inherit;padding:10px 12px;resize:vertical}
.vxtxt:focus{outline:none;border-color:var(--a1)}
.vxsel{background:var(--panel2,#1e1b26);border:1px solid var(--line);border-radius:8px;color:inherit;font:inherit;padding:6px 8px;min-width:220px}
.dk-pads .pad.empty{color:#5b6070;font-size:18px;font-weight:400;background:#16181e;box-shadow:inset 0 0 0 1px #2a2e38,inset 0 2px 6px #0008}
.dk-pads .pad.empty::before{display:none}
.dk-pads .pad.empty:hover{color:#a1a1aa;box-shadow:inset 0 0 0 1px #4b5060}
.ctxmenu{position:fixed;z-index:60;min-width:210px;background:#1b1e26;border:1px solid #303542;border-radius:11px;padding:5px;box-shadow:0 12px 32px #000c}
.ctxmenu .cm-h{padding:7px 10px 6px;font-size:11.5px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:260px}
.ctxmenu button{display:block;width:100%;text-align:left;padding:9px 10px;border-radius:7px;font-size:13.5px}
.ctxmenu button:hover{background:#272b35}.ctxmenu button.danger{color:var(--err)}
.smprow{display:flex;align-items:center;gap:10px;padding:5px 10px;border-top:1px solid var(--line);font-size:13.5px}
.smprow span{flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.smprow em{font-style:normal;color:var(--muted);font-size:12px}
.smprow .ib svg{width:13px;height:13px}
.mxrow #vxfx{flex-wrap:wrap}
.vxrec{display:flex;flex-direction:column;align-items:center;gap:10px;margin-top:16px}
.vxbtn{width:96px;height:96px;border-radius:50%;background:radial-gradient(circle at 40% 35%,#ff6b6b,#dc2626 60%,#991b1b);box-shadow:0 0 0 6px #ef444422,0 8px 24px #0009;color:#fff;font-weight:800;font-size:13px}
.vxbtn.on{animation:vxp 1s infinite}
@keyframes vxp{50%{box-shadow:0 0 0 16px #ef444400,0 8px 24px #0009}}
.vxlvl{width:220px;height:8px;border-radius:5px;background:#1c1f26;overflow:hidden}.vxlvl i{display:block;height:100%;width:0;background:linear-gradient(90deg,#22c55e,#facc15,#ef4444)}
.vxt{font-variant-numeric:tabular-nums;color:var(--muted);font-size:13px}
.dk-strip{display:flex;flex-direction:column;align-items:center;gap:6px;background:linear-gradient(180deg,#191b21,#121318);border:1px solid #262a33;border-radius:12px;padding:10px 6px}
.dk-strip .chn{font-size:10px;font-weight:800;letter-spacing:2px;color:var(--dc)}
.knob{display:flex;flex-direction:column;align-items:center;gap:1px;cursor:ns-resize;touch-action:none;user-select:none}
.knob svg{width:40px;height:40px;display:block}
.knob .kt{fill:none;stroke:#2a2d36;stroke-width:4;stroke-linecap:round}
.knob .ka{fill:none;stroke:var(--kc,var(--dc));stroke-width:4;stroke-linecap:round}
.knob .kb{fill:url(#knobg)}
.knob .kp{stroke:#fff;stroke-width:2.2;stroke-linecap:round}
.knob span{font-size:9px;font-weight:700;letter-spacing:.6px;color:#8b90a0}
.knob.kill span{color:var(--err)}
.vrow2{display:flex;gap:6px;align-items:flex-end;margin-top:4px}
.vf-slot{height:110px}
.vf-knob{top:0}
.vu{width:8px;height:110px;border-radius:3px;background:#0d0e12;display:block}
.dk-strip .dk-pfl{width:40px;height:30px;padding:0}
@media (max-width:1180px){.jog{width:140px;height:140px}.jog-cover{width:72px;height:72px;margin:-36px 0 0 -36px}.jog-prog{-webkit-mask:radial-gradient(circle,transparent 0 65px,#000 66px);mask:radial-gradient(circle,transparent 0 65px,#000 66px)}}
.dk-head{display:flex;align-items:center;gap:12px;min-width:0}
.dk-cover{width:52px;height:52px;border-radius:10px;background:var(--panel2) center/cover no-repeat;flex:none;display:grid;place-items:center;color:var(--faint);position:relative}
.dk-letter{position:absolute;left:-6px;top:-6px;width:22px;height:22px;border-radius:7px;background:var(--dc);color:#fff;font-weight:700;font-size:12px;display:grid;place-items:center}
.dk-meta{flex:1;min-width:0}
.dk-bpm{text-align:right;line-height:1.1}
.dk-bpm b{display:block;font-size:20px;font-variant-numeric:tabular-nums}
.dk-bpm small{color:var(--muted);font-size:11px;letter-spacing:.8px}
.dk-wave{width:100%;height:74px;border-radius:10px;background:var(--bg);cursor:pointer;display:block}
.dk-time{display:flex;justify-content:space-between;font-size:12px;color:var(--muted);font-variant-numeric:tabular-nums;margin-top:-4px}
.dk-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.dk-btn{height:40px;min-width:54px;padding:0 12px;border-radius:11px;background:var(--panel2);border:1px solid var(--line);font-weight:700;font-size:13px;letter-spacing:.5px;display:grid;place-items:center}
.dk-btn:hover{border-color:#3a4050}
.dk-play{background:var(--dc);border-color:transparent;color:#fff;min-width:64px}
.dk-play svg{width:20px;height:20px}
.dk-cue{color:#fbbf24}
.dk-row .sp{flex:1}
.dk-grid{display:grid;grid-template-columns:72px 1fr 66px;align-items:center;gap:6px 10px;font-size:12.5px;color:var(--muted)}
.dk-grid output{font-variant-numeric:tabular-nums;text-align:right;color:var(--text);font-size:12px;white-space:nowrap}
.deck input[type=range],.xf input[type=range]{-webkit-appearance:none;appearance:none;height:4px;border-radius:4px;background:#2b303c;outline:0;cursor:pointer;width:100%}
.deck input[type=range]::-webkit-slider-thumb,.xf input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:14px;height:14px;border-radius:50%;background:#fff;box-shadow:0 0 0 3px color-mix(in srgb,var(--dc,#fff) 45%,transparent)}
.dk-sync{height:28px;padding:0 8px;border-radius:8px;background:var(--panel2);border:1px solid var(--line);font-size:11.5px;font-weight:700;color:var(--text)}
.dk-sync:hover{border-color:var(--dc)}
.xfrow{display:flex;align-items:center;justify-content:center;gap:22px;margin:16px 0 4px;flex-wrap:wrap}
.xf{display:flex;align-items:center;gap:12px;background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:12px 18px;width:min(460px,100%)}
.xf b{font-size:13px;width:22px;height:22px;border-radius:7px;display:grid;place-items:center;color:#fff;background:var(--a1)}
.xf b:last-child{background:var(--a2)}
.xf input[type=range]{height:8px;background:linear-gradient(90deg,var(--a1),#2b303c 50%,var(--a2))}
.mixctl{display:flex;align-items:center;gap:10px}
.mixctl .go.sm{box-shadow:none}
.djrow .acts{gap:6px}
.ab{width:36px;height:32px;border-radius:9px;font-weight:700;font-size:13px;border:1px solid var(--line);background:var(--panel2)}
.ab.a:hover{border-color:var(--a1);color:#ff8aa5}.ab.b:hover{border-color:var(--a2);color:#c4b5fd}
.ab.on{color:#fff;border-color:transparent}.ab.a.on{background:var(--a1)}.ab.b.on{background:var(--a2)}
.dk-bpm{min-width:64px}
.dk-beats{display:flex;gap:3px;justify-content:flex-end;margin-top:5px}
.dk-beats i{width:9px;height:5px;border-radius:2px;background:#2b303c;transition:background .08s}
.dk-beats i.on{background:color-mix(in srgb,var(--dc) 55%,#2b303c)}
.dk-beats i.hit{background:var(--dc);box-shadow:0 0 8px var(--dc)}
.dk-sync,.dk-pfl{min-width:0;padding:0 11px;font-size:12px;color:var(--muted)}
.dk-sync.on{color:#fff;background:#0ea5e9;border-color:transparent}
.dk-pfl svg{width:18px;height:18px}
.dk-pfl.on{color:#0b0c10;background:#fbbf24;border-color:transparent}
.dk-row2{gap:6px}
.dk-hots,.dk-loops{display:flex;gap:5px}
.dk-hot{width:34px;height:30px;border-radius:8px;border:1px solid var(--line);background:var(--panel2);font-weight:700;font-size:12.5px;color:var(--faint)}
.dk-hot.set{background:var(--hc);color:#0b0c10;border-color:transparent}
.dk-hot:hover{border-color:var(--hc)}
.dk-lbl{color:var(--faint);display:flex}.dk-lbl svg{width:16px;height:16px}
.dk-loop{width:34px;height:30px;border-radius:8px;border:1px solid var(--line);background:var(--panel2);font-weight:700;font-size:12.5px;color:var(--muted)}
.dk-loop.on{background:#22c55e;color:#0b0c10;border-color:transparent}
.recb{display:flex;align-items:center;gap:7px;font-size:13.5px}
.recb svg{width:15px;height:15px}
#recbtn svg{color:#f43f5e}
#limbtn.on svg{color:var(--ok)}#limbtn.work{border-color:var(--warn);box-shadow:0 0 12px #ffb45455}#limbtn.work svg{color:var(--warn)}
#recbtn.on{background:#f43f5e;color:#fff;border-color:transparent;font-variant-numeric:tabular-nums}
#recbtn.on svg{color:#fff;animation:blink 1s steps(2) infinite}
@keyframes blink{50%{opacity:.25}}
.keys .kgrid{display:grid;grid-template-columns:1fr 1fr;gap:8px 20px;margin-top:12px;font-size:13.5px;color:var(--muted)}
.keys .kgrid b{color:var(--text)}
kbd{font:600 11.5px "Segoe UI",system-ui;background:var(--panel2);border:1px solid var(--line);border-bottom-width:2px;border-radius:5px;padding:1px 6px;color:var(--text);margin-right:3px}
.plsample{margin:12px 0 0;padding:10px 12px;border:1px solid var(--line);border-radius:10px;font-size:13px;color:var(--muted);display:flex;flex-direction:column;gap:3px;max-height:140px;overflow:hidden}
.plsample i{font-style:normal;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.dlg-choice{display:flex;flex-direction:column;gap:10px;margin-top:18px}
.dlg-choice .go,.dlg-choice .btn-ghost{width:100%;justify-content:center;margin:0}
.chk{display:flex;align-items:center;gap:10px;margin-top:14px;font-size:14px;cursor:pointer}
.chk input{width:17px;height:17px;accent-color:#ff4d79}
.chk span{flex:1}.chk small{display:block;color:var(--muted);font-size:12.5px;margin-top:2px}
.fwrow{display:flex;align-items:center;gap:10px;padding:11px 0;border-top:1px solid var(--line);font-size:14px}
.fwrow .ft{flex:1;min-width:0}.fwrow .ft b{display:block;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.fwrow .ft span{color:var(--muted);font-size:12.5px}
.box.dlg.wide{width:min(620px,94vw)}
.exlist{margin-top:12px;max-height:290px;overflow:auto;border:1px solid var(--line);border-radius:10px}
.exlist label{display:flex;align-items:center;gap:10px;padding:7px 12px;border-top:1px solid var(--line);font-size:13.5px;cursor:pointer}
.exlist label:first-child{border-top:0}
.exlist label span{flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.exlist label em{font-style:normal;color:var(--muted);font-size:12px}
.exlist input{accent-color:#ff4d79}
.expre{display:flex;gap:8px;flex-wrap:wrap;margin-top:12px}
.expre .btn-ghost{padding:6px 12px;font-size:13px}
.exsum{margin-top:10px;font-size:13px;color:var(--muted)}
.exdest{display:flex;gap:8px;margin-top:12px}
.exdest input{flex:1;min-width:0;background:var(--bg);color:var(--text);border:1px solid var(--line);border-radius:10px;padding:9px 10px;font:inherit;font-size:14px}
.usbb{display:inline-flex;align-items:center;gap:6px;margin-right:10px}
.usbb svg{width:16px;height:16px}
.telqr{display:flex;gap:16px;align-items:center;margin-top:14px}
.telqr .qr{width:170px;height:170px;flex:none;background:#fff;border-radius:12px;padding:8px;display:grid;place-items:center;color:#111;font-size:12px;text-align:center}
.telqr .qr svg{width:100%;height:100%}
.telqr .u{font-size:12.5px;color:var(--muted);line-height:1.5}.telqr .u code{word-break:break-all;color:var(--text)}
.telqr .u b{color:var(--text);font-size:13.5px}
.telst{margin-top:12px;font-size:13px}.telst.on{color:var(--ok)}
.telfw{margin-top:12px;padding:12px 14px;border-radius:10px;background:rgba(245,158,11,.1);border:1px solid rgba(245,158,11,.35);display:flex;flex-direction:column;gap:8px;font-size:13px;line-height:1.45}
.telfw b{color:#fbbf24}.telfw .go{align-self:flex-start}.telfw small{color:var(--muted)}.telfw.ok{background:transparent;border-color:var(--line);color:var(--muted)}
.mxgrid{display:grid;grid-template-columns:1fr 420px;gap:20px;align-items:start}
@media (max-width:980px){.mxgrid{grid-template-columns:1fr}}
.mxside .card{margin-bottom:14px}.mxside p{font-size:13px}
.btn-ghost.sm2{padding:7px 12px;font-size:13px;margin-left:6px}
.mxrow{display:flex;align-items:center;gap:10px;margin-top:12px;font-size:13px}
.mxrow>span{width:92px;flex:none;color:var(--muted)}
.mxrow select{flex:1;min-width:0;background:var(--bg);color:var(--text);border:1px solid var(--line);border-radius:9px;padding:7px 8px;font:inherit;font-size:13px}
.mxrow input[type=range]{flex:1}.mxrow output{width:44px;text-align:right;color:var(--muted)}
.seg.mini button{padding:6px 9px;font-size:12.5px;white-space:nowrap}
.mxrow .seg{flex-wrap:nowrap}
.mxsounds{display:flex;flex-wrap:wrap;gap:8px;margin-top:12px}
.mxsnd{display:inline-flex;align-items:center;gap:6px;padding:7px 11px;border:1px solid var(--line);border-radius:999px;font-size:13px;background:var(--bg)}
.mxsnd svg{width:13px;height:13px}.mxsnd.user{border-style:dashed}.mxsnd.on{border-color:#ff4d79;color:#fff}
.mxtitle{width:100%;margin-top:12px;background:var(--bg);color:var(--text);border:1px solid var(--line);border-radius:10px;padding:10px 12px;font:inherit;font-size:14px}
.mxsum{margin-top:10px;font-size:13px;color:var(--muted);line-height:1.5}
.mxlist{gap:0}
.mxtrk{display:flex;align-items:center;gap:10px;background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:8px 10px;cursor:grab}
.mxtrk.drag{opacity:.4}.mxtrk.over{border-color:#ff4d79}
.mxtrk .num{width:22px;text-align:center;color:var(--muted);font-size:12.5px;flex:none}
.mxtrk .meta{flex:1;min-width:0}.mxtrk .t{font-weight:600;font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.mxtrk .s{color:var(--muted);font-size:12.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.mxtrk .bad{color:var(--err)}
.mxtr{display:flex;align-items:center;gap:8px;padding:7px 10px 7px 42px;font-size:12.5px;color:var(--muted);flex-wrap:wrap}
.mxtr::before{content:'';width:2px;height:22px;background:linear-gradient(#ff4d79,#9b7bff);border-radius:2px;margin-right:4px}
.mxtr select{background:var(--bg);color:var(--text);border:1px solid var(--line);border-radius:8px;padding:4px 6px;font:inherit;font-size:12.5px}
.mxtr .pv{display:inline-flex;align-items:center;gap:5px;padding:4px 10px;border:1px solid var(--line);border-radius:999px;color:var(--text)}
.mxtr .pv svg{width:12px;height:12px}.mxtr .pv.on{border-color:#ff4d79}
.mxtr .note{flex-basis:100%;padding-left:10px}
.mxana{display:flex;align-items:center;gap:10px;font-size:13px;color:var(--muted);margin:0 0 12px}
.mxana .bar{flex:1;max-width:260px;margin:0}
.mxempty{border:1px dashed var(--line);border-radius:14px;padding:30px;text-align:center;color:var(--muted);font-size:14px;line-height:1.6}
.mxlh{display:flex;align-items:center;gap:10px;padding:8px 12px;background:var(--panel2);font-size:13px;font-weight:600;border-top:1px solid var(--line)}
.mxlh:first-child{border-top:0}.mxlh em{font-style:normal;color:var(--muted);font-weight:400}
.outrow{display:flex;align-items:center;gap:12px;margin-top:10px}
.outrow span{width:84px;color:var(--muted);font-size:13.5px}
.outrow select{flex:1;max-width:460px;background:var(--bg);color:var(--text);border:1px solid var(--line);border-radius:10px;padding:9px 10px;font:inherit;font-size:14px}
.dk-key{font-size:11px;font-weight:700;color:var(--muted);margin-top:3px;letter-spacing:.3px}
.dk-key b{display:inline;font-size:11px;color:#fff;background:#334155;border-radius:4px;padding:0 5px;margin-right:4px}
.dk-key.ok b{background:#16a34a}
.djbottom{display:grid;grid-template-columns:minmax(300px,380px) 1fr;gap:18px;margin-top:26px;align-items:start}
.djbottom section{margin-top:0}
.setpanel{position:sticky;top:12px}
.setnow{font-size:12.5px;color:var(--muted);margin:-4px 2px 10px;min-height:1em}
.setnow b{color:var(--text);font-weight:600}
.setlist{gap:6px;max-height:62vh;overflow:auto;padding-right:2px}
.setitem{display:flex;align-items:center;gap:10px;background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:8px 8px 8px 6px;cursor:grab}
.setitem.drag{opacity:.4}
.setitem.over{border-color:var(--a1)}
.setitem.now{border-color:#22c55e;background:linear-gradient(90deg,#22c55e18,transparent 70%),var(--panel)}
.setitem.next{border-color:#38bdf8}
.setitem.done{opacity:.45}
.setitem .num{width:22px;text-align:center;color:var(--faint);font-size:12px;font-variant-numeric:tabular-nums}
.setitem .meta{min-width:0}
.setitem .t{font-size:13.5px}
.setitem .s{font-size:12px}
.setitem .ib{width:28px;height:28px}
.setitem .thumb{width:52px;height:34px;flex:none;border-radius:7px}
.setempty{border:1px dashed var(--line);border-radius:12px;padding:22px 16px;text-align:center;color:var(--faint);font-size:13px}
.ab.plus{font-size:16px;line-height:1}
.ab.plus.on{background:#22c55e;color:#0b0c10}
#autodj.on{background:#22c55e;color:#0b0c10;border-color:transparent}
.autodjb{width:100%;justify-content:center;margin-bottom:10px;padding:11px;font-weight:600}
.autorow{display:flex;gap:8px;margin-bottom:10px}.autorow .autodjb{margin-bottom:0;flex:1;width:auto}#autodir{flex:none;padding:11px 14px;font-weight:600}
#autodj svg{width:16px;height:16px}
.tag.key{color:#e2e8f0}
@media (max-width:980px){.djbottom{grid-template-columns:1fr}.setpanel{position:static}}
@media (max-width:900px){.dj{grid-template-columns:1fr}}

/* ---- Onglets & paramètres ---- */
.tabs{display:flex;background:var(--panel);border:1px solid var(--line);border-radius:11px;padding:3px;gap:2px}
.tabs button{display:flex;align-items:center;gap:7px;padding:7px 14px;border-radius:8px;font-size:14px;color:var(--muted);transition:.15s}
.tabs button svg{width:16px;height:16px}
.tabs button.on{background:var(--panel2);color:var(--text);box-shadow:inset 0 0 0 1px var(--line)}
.tabs button:hover{color:var(--text)}
.card{background:var(--panel);border:1px solid var(--line);border-radius:16px;padding:20px;margin-bottom:14px}
.card h3{margin:0 0 4px;font-size:16px;font-weight:600}
.card p{margin:0 0 14px;color:var(--muted);font-size:13.5px;max-width:640px}
.go.sm{padding:9px 18px;font-size:14px;box-shadow:none}
.lnk{color:var(--muted);font-size:13px;text-decoration:underline;text-underline-offset:3px}
.lnk:hover{color:var(--text)}
.st .lnk{color:var(--a1);margin-left:6px}
@media (max-width:760px){header{flex-wrap:wrap}}

/* ---- Installation ---- */
.overlay{position:fixed;inset:0;background:#0b0c10f0;backdrop-filter:blur(6px);display:none;place-items:center;z-index:10}
.overlay.show{display:grid}
.box{width:min(420px,90vw);text-align:center;padding:30px;background:var(--panel);border:1px solid var(--line);border-radius:18px}
.box h3{margin:16px 0 6px;font-size:18px}
.box p{margin:0;color:var(--muted);font-size:14px}
.spin{width:44px;height:44px;margin:0 auto;border-radius:50%;border:3px solid var(--line);border-top-color:var(--a1);animation:sp 0.9s linear infinite}
@keyframes sp{to{transform:rotate(360deg)}}
.box .bar{margin-top:18px}
.box .go{margin:18px auto 0}

/* ---- Notifications ---- */
.toasts{position:fixed;left:50%;bottom:var(--toast-b,22px);transform:translateX(-50%);display:flex;flex-direction:column;gap:8px;z-index:20}
.toast{background:var(--panel2);border:1px solid var(--line);padding:10px 16px;border-radius:10px;font-size:14px;box-shadow:0 10px 30px #0008;animation:tin .2s ease-out}
.toast.ok{border-color:#34d39955}.toast.err{border-color:#f8717166}
@keyframes tin{from{opacity:0;transform:translateY(8px)}}
@media (max-width:640px){.thumb{width:80px;height:45px}.search{width:150px}}

/* =====================  Thème 4.0  ===================== */
body{font-family:var(--f-body);font-size:15px;display:grid;grid-template-columns:232px minmax(0,1fr);
  background:radial-gradient(900px 520px at 18% -10%, rgba(255,77,121,.15), transparent 70%),var(--bg);background-attachment:fixed}
h1,h2,h3,.sh h2,.brand h1,.card h3,.dlg h3,.hello{font-family:var(--f-display);letter-spacing:-.2px}
.dk-bpmv,.dk-cur,.dk-rem,.tt-pv,.tt-ltime,.count,.dur,.pl-time,.mxtrk .num,kbd{font-family:var(--f-mono)}
main{max-width:1020px;width:100%;margin:0 auto;padding:28px 32px 60px}
body.dj-mode main{max-width:1400px}body.mx-mode main{max-width:1280px}
/* Barre latérale */
.side{position:sticky;top:0;height:100vh;box-sizing:border-box;padding:22px 14px 16px;display:flex;flex-direction:column;gap:22px;border-right:1px solid rgba(255,255,255,.07);background:rgba(12,11,16,.55);backdrop-filter:blur(14px);z-index:16;overflow-y:auto}
.side .brand{display:flex;align-items:center;gap:10px;padding:0 8px}
.side .logo{width:34px;height:34px;border-radius:10px;background:none;box-shadow:0 6px 18px #ff4d7933;overflow:hidden}.side .logo svg{width:100%;height:100%;display:block}
.side .logo svg{width:30px;height:30px;color:var(--ink)}
.side .brand h1{font-size:19px;font-weight:700;margin:0;white-space:nowrap}
.ver{font-family:var(--f-mono);font-size:11px;background:transparent;border:1px solid rgba(255,255,255,.14);border-radius:6px;padding:2px 6px;vertical-align:2px}
.newver{display:inline-block;margin:6px 0 0;color:var(--ink);background:var(--ok);box-shadow:none}
.side .tabs{flex-direction:column;background:none;border:0;padding:0;gap:4px}
.side .tabs button{min-height:44px;padding:0 12px;border-radius:11px;gap:12px;font-size:15px;color:#c9c5d2;justify-content:flex-start;width:100%}
.side .tabs button svg{width:18px;height:18px}
.side .tabs button:hover{background:rgba(255,255,255,.05);color:var(--text)}
.side .tabs button.on{background:rgba(255,77,121,.14);color:#fff;font-weight:600;box-shadow:none}
.side .tabs button.on svg{color:var(--a1)}
.side-sec{display:flex;flex-direction:column;gap:8px;padding:0 12px;font-size:14px;color:#c9c5d2}
.side-sec .t{font-size:11px;letter-spacing:1.4px;color:var(--muted);font-weight:600}
.side-sec .r{display:flex;justify-content:space-between;gap:8px}.side-sec .r span:first-child{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.side-sec .r em{font-style:normal;font-family:var(--f-mono);font-size:12px;color:var(--muted)}
.side-foot{margin-top:auto;display:flex;flex-direction:column;gap:8px}
.side-foot p{margin:0 12px 4px;font-size:12.5px;color:var(--muted)}
.side-btn{display:flex;align-items:center;gap:10px;min-height:44px;padding:0 12px;border-radius:12px;background:rgba(255,255,255,.045);border:1px solid rgba(255,255,255,.08);font-size:13.5px;color:#c9c5d2;text-align:left}
.side-btn:hover{border-color:rgba(255,255,255,.18);color:var(--text)}
.side-btn .dot{width:9px;height:9px;border-radius:50%;background:#4a4656;flex:none}
.side-btn.on .dot{background:var(--ok);box-shadow:0 0 10px var(--ok)}
.vhead{margin:4px 0 16px}
.hello{margin:0;font-size:32px;font-weight:700;letter-spacing:-.6px;text-wrap:balance}
body.dj-mode .vhead,body.mx-mode .vhead,body.set-mode .vhead{display:none}
/* Surfaces en verre */
.hero,.card,.item,.deck,.mxtrk,.dk-strip,.vwaves{border-color:rgba(255,255,255,.08)}
.hero,.card,.item,.deck,.mxtrk{background:rgba(255,255,255,.045)}
.hero{border-radius:18px;border-color:rgba(255,77,121,.45);box-shadow:0 0 0 4px rgba(255,77,121,.08),0 18px 40px rgba(0,0,0,.4)}
.field{background:rgba(0,0,0,.25);border-color:rgba(255,255,255,.1);border-radius:14px}
.field input{font-size:17px}
.item{border-radius:16px}.item:hover{border-color:rgba(255,255,255,.16)}
.card{border-radius:18px}
.sh h2{font-size:18px;font-weight:700;text-transform:none;letter-spacing:-.2px;color:var(--text)}
.go{color:var(--ink);box-shadow:none;border-radius:12px;font-weight:600}
.go:hover{filter:brightness(1.1);transform:none}
.btn-ghost{background:rgba(255,255,255,.04);border-color:rgba(255,255,255,.12);border-radius:11px}
.btn-ghost:hover{background:rgba(255,255,255,.08);border-color:rgba(255,255,255,.22)}
.seg{background:rgba(255,255,255,.05);border-color:transparent;border-radius:11px}
.seg button.on{background:rgba(255,255,255,.12);box-shadow:none}
.tag{font-family:var(--f-mono);font-size:11px}
.box{background:#17151e;border:1px solid rgba(255,255,255,.1);border-radius:20px}
.overlay{backdrop-filter:blur(8px)}
.dlg-ic{background:var(--a1);color:var(--ink);box-shadow:none}
.player{left:232px;background:rgba(22,20,28,.92);backdrop-filter:blur(16px);border-top:1px solid rgba(255,255,255,.09)}
.toast{border-radius:12px}
:focus-visible{outline:2px solid var(--a1);outline-offset:2px}
[hidden]{display:none!important}
/* Copilote */
body:not(.dj-mode):not(.mx-mode):not(.set-mode) main{max-width:1320px}
#v-main{display:grid;grid-template-columns:minmax(0,1fr) 310px;column-gap:22px;align-items:start}
#v-main>*{grid-column:1;min-width:0}
#v-main>#copi{grid-column:2;grid-row:1/span 40;position:sticky;top:20px;margin:0}
.chips{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-top:14px}
.chips button{min-height:34px;padding:0 13px;border-radius:999px;border:1px solid rgba(255,255,255,.12);background:rgba(255,255,255,.04);color:#c9c5d2;font-size:13px}
.chips button:hover{border-color:rgba(255,77,121,.6);color:#fff}
.chip-k{margin-left:auto;font-size:12px;color:var(--faint)}
kbd{font-size:11px;background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.14);border-radius:6px;padding:2px 6px;color:var(--muted)}
.cpnote{margin:0 2px 10px;color:var(--muted);font-size:13.5px}
.cplist{display:flex;flex-direction:column}
.cprow{display:flex;align-items:center;gap:12px;padding:8px 4px;border-top:1px solid rgba(255,255,255,.06);min-height:48px}
.cprow .meta{flex:1;min-width:0}.cprow .t{font-weight:600;font-size:14.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.cprow .s{font-size:12.5px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.cprow .mono{font-family:var(--f-mono);font-size:12.5px;white-space:nowrap}
.cprow .keyc{font-family:var(--f-mono);font-size:11.5px;color:var(--ok);border:1px solid rgba(79,214,165,.45);border-radius:6px;padding:1px 6px;min-width:34px;text-align:center}
.cprow .keyc:empty{visibility:hidden}
.cprow button{min-width:36px;height:36px;padding:0 9px;border-radius:9px;border:1px solid rgba(255,255,255,.14);font-size:13px;font-weight:600;display:grid;place-items:center}
.cprow button:hover{background:rgba(255,255,255,.08)}
.cprow button svg{width:13px;height:13px}
.cprow button[data-cp="a"]{color:var(--a1)}.cprow button[data-cp="b"]{color:#b9a3ff}
.cprow.sel{background:rgba(255,77,121,.08);border-radius:10px}
.copi h3{margin:0 0 4px;font-size:17px}
.copi .in{display:flex;flex-direction:column;gap:6px;padding:14px 0;border-top:1px solid rgba(255,255,255,.07)}
.copi .in:first-child{border-top:0}
.copi .k{font-size:11px;letter-spacing:1.4px;font-weight:600}
.copi .k.w{color:var(--warn)}.copi .k.g{color:var(--ok)}.copi .k.v{color:#b9a3ff}.copi .k.n{color:var(--muted)}
.copi .tx{font-size:14px;line-height:1.45}
.copi .in button{align-self:flex-start;min-height:40px;padding:0 14px;border-radius:11px;border:1px solid rgba(255,255,255,.14);font-size:13.5px;margin-top:2px}
.copi .in button.pri{border:0;background:var(--text);color:var(--bg);font-weight:600}
.copi .in button:hover{filter:brightness(1.15)}
.copi .bar{margin:4px 0 0}
.box.cmd{width:min(640px,94vw);padding:0;text-align:left;overflow:hidden;align-self:flex-start;margin-top:12vh}
.cmd-in{display:flex;align-items:center;gap:12px;padding:6px 16px;border-bottom:1px solid rgba(255,255,255,.08)}
.cmd-in svg{color:var(--a1);width:20px;height:20px}
.cmd-in input{flex:1;min-width:0;height:52px;background:none;border:0;outline:0;color:var(--text);font:inherit;font-size:17px}
#cmdlist{max-height:46vh;overflow:auto;padding:0 12px}
.cmd-help{margin:0;padding:12px 18px;font-size:12.5px;color:var(--muted);border-top:1px solid rgba(255,255,255,.08)}
.cmd-help em{font-style:normal;color:#c9c5d2}
.cpmix{border:1px solid rgba(255,77,121,.35);background:rgba(255,77,121,.07);border-radius:14px;padding:12px 14px;margin-bottom:12px;font-size:13.5px;line-height:1.45;display:flex;flex-direction:column;gap:8px}
.cpmix b.h{font-family:var(--f-display);font-size:14.5px;display:flex;align-items:center;gap:7px}
.cpmix b.h svg{width:15px;height:15px;color:var(--a1)}
.cpmix .acts{display:flex;gap:8px;flex-wrap:wrap}
.cpmix button{min-height:38px;padding:0 13px;border-radius:10px;border:1px solid rgba(255,255,255,.16);font-size:13px}
.tag.nrg{color:var(--warn)}
.setprep{margin:0 0 10px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;background:rgba(255,255,255,.03)}
.setprep .pt{font-weight:600;font-size:13px}.setprep small{display:block;color:var(--muted);font-size:11.5px;margin-top:6px}
.setprep .pb{height:6px;border-radius:3px;background:rgba(255,255,255,.08);margin:9px 0 8px;overflow:hidden}.setprep .pb i{display:block;height:100%;width:0;background:var(--a1);transition:width .3s}
.setprep .pa{display:flex;gap:14px}.setprep .pa .lnk{font-size:12.5px}
#autodj.prep{opacity:.75}
#smartbtn.on{background:linear-gradient(135deg,#ec4899,#8b5cf6);color:#fff;border-color:transparent}
.smartoff{opacity:.4}
.smartl{display:block;margin-top:6px;color:#e9d5ff}.smartl svg{width:13px;height:13px;vertical-align:-2px;margin-right:5px;color:#c084fc}
.askov{z-index:40}.askov .box{animation:askin .16s ease-out}
@keyframes askin{from{transform:translateY(8px) scale(.98);opacity:0}to{transform:none;opacity:1}}
#askbox .dlg-ic.warn{background:linear-gradient(135deg,#ff6b6b,#e5484d);box-shadow:0 8px 24px #e5484d40}
#askbox p{color:var(--muted);line-height:1.5;margin-top:6px}
#askbox{width:min(540px,92vw)}#askbox .dlg-ic{color:#fff}#askbox .dlg-ic svg{width:22px;height:22px}
#askbox .dlg-btns{flex-wrap:wrap}
#askbox .dlg-btns.col{flex-direction:column;align-items:stretch;gap:8px}
#askbox .dlg-btns.col button{justify-content:flex-start;text-align:left;padding:11px 14px;margin:0}
#askbox .dlg-btns.col button:last-child{justify-content:center;margin-top:4px}
#askbox .ai{font-size:18px;width:26px;text-align:center;flex:none}
#askbox .al{display:flex;flex-direction:column}#askbox .al small{font-size:12px;font-weight:400;opacity:.7;margin-top:2px}
#askbox .dlg-btns.col .btn-ghost:hover{border-color:var(--a1)}
.go.danger{background:linear-gradient(135deg,#ff6b6b,#e5484d);box-shadow:0 8px 22px #e5484d35}
.djlibpanel .sh{flex-wrap:wrap;row-gap:6px}#setall{font-size:12.5px;white-space:nowrap}
#autodj.on svg{animation:autopulse 1.6s ease-in-out infinite}
@keyframes autopulse{0%,100%{transform:scale(1);opacity:1}50%{transform:scale(1.12);opacity:.75}}
.tag.dz{color:#a238ff;border-color:#a238ff55}
.dzinfo{font-size:12.5px;color:var(--muted);margin-top:8px}
.rollb{margin-top:14px;padding-top:12px;border-top:1px solid var(--line)}.rollb .lnk{font-size:12.5px;color:var(--muted)}
.setpanel .sh{flex-wrap:wrap;row-gap:4px;gap:8px}.setpanel .sh .count:empty{display:none}.setpanel .sh .lnk{font-size:12.5px}.setpanel .sh h2{white-space:nowrap}.setpanel .sh .lnk{white-space:nowrap}
.tltxt{margin:14px 0 0;max-height:46vh;overflow:auto;background:var(--bg);border:1px solid var(--line);border-radius:10px;padding:12px 14px;font:12.5px/1.6 var(--f-mono);white-space:pre-wrap;color:var(--text)}
#tlorig button:disabled{opacity:.35;cursor:default}
.cpmix .cpe{display:flex;align-items:center;gap:10px;flex-wrap:wrap;font-size:12.5px;color:var(--muted)}
.cpmix .cpe .seg button{min-height:30px;padding:0 10px;border:0;font-size:12px}
.cpmix .cpl{display:flex;flex-direction:column;gap:6px}
.cpmix .cpi{display:flex;align-items:center;gap:10px;padding:7px 8px 7px 10px;border-radius:10px;background:rgba(255,255,255,.04)}
.cpmix .cpi.best{background:rgba(255,77,121,.1)}
.cpmix .cpi .m{flex:1;min-width:0;display:flex;flex-direction:column}
.cpmix .cpi .m b{font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.cpmix .cpi .m small{font-size:11.5px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.cpmix .cpi button{min-height:32px;flex:none}
.cpmix button.pri{border:0;background:var(--a1);color:var(--ink);font-weight:600}
@media (max-width:1180px){#v-main{grid-template-columns:minmax(0,1fr)}#v-main>#copi{grid-column:1;grid-row:auto;position:static;margin-top:18px}}
@media (max-width:900px){
  body{display:block}
  .side{position:static;height:auto;flex-direction:row;flex-wrap:wrap;align-items:center;gap:10px;padding:12px 14px;border-right:0;border-bottom:1px solid rgba(255,255,255,.07)}
  .side .tabs{flex-direction:row;flex-wrap:wrap;flex:1 1 100%;order:3}
  .side .tabs button{width:auto}
  .side-sec,.side-foot p{display:none}
  .side-foot{margin:0 0 0 auto;flex-direction:row}
  .player{left:0}
  main{padding:18px 16px 60px}
  .hello{font-size:24px}
}
@media (prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
</style>
</head>
<body>
<aside class="side" aria-label="Navigation">
  <div class="brand">
    <div class="logo"><svg viewBox="8 8 240 240" aria-hidden="true"><defs><linearGradient id="lg-g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#ff4d79"/><stop offset=".55" stop-color="#d24bd8"/><stop offset="1" stop-color="#7c5cff"/></linearGradient><radialGradient id="lg-h" cx=".3" cy=".2" r=".9"><stop offset="0" stop-color="#fff" stop-opacity=".28"/><stop offset=".6" stop-color="#fff" stop-opacity="0"/></radialGradient><mask id="lg-m"><rect width="256" height="256" fill="#fff"/><path d="M112 92v52" stroke="#000" stroke-width="15" stroke-linecap="round"/><path d="M90 126l22 22 22-22" fill="none" stroke="#000" stroke-width="15" stroke-linecap="round" stroke-linejoin="round"/></mask></defs><rect x="8" y="8" width="240" height="240" rx="64" fill="url(#lg-g)"/><rect x="8" y="8" width="240" height="240" rx="64" fill="url(#lg-h)"/><path d="M78 74c0-14 15-22 27-15l92 54c12 7 12 23 0 30l-92 54c-12 7-27-1-27-15z" fill="#fff" mask="url(#lg-m)"/><path d="M196 30l7 19 19 7-19 7-7 19-7-19-19-7 19-7z" fill="#fff"/><path d="M226 84l3.5 9 9 3.5-9 3.5-3.5 9-3.5-9-9-3.5 9-3.5z" fill="#fff" opacity=".85"/></svg></div>
    <div><h1>YT MP3 <span class="ver" id="appver"></span></h1><span class="newver" id="newver" hidden></span></div>
  </div>
  <nav class="tabs">
      <button data-tab="main" class="on"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12m0 0-4-4m4 4 4-4M4 20h16"/></svg>Convertir</button>
      <button data-tab="dj"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="7" cy="12" r="4.5"/><circle cx="17" cy="12" r="4.5"/><circle cx="7" cy="12" r="1"/><circle cx="17" cy="12" r="1"/></svg>Mix</button>
      <button data-tab="mx"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="5" width="20" height="14" rx="2"/><circle cx="8" cy="12" r="2.5"/><circle cx="16" cy="12" r="2.5"/><path d="M8 9.5h8M8 14.5h8"/></svg>Mixtape</button>
      <button data-tab="set"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/></svg>Paramètres</button>
    </nav>
  <div class="side-sec" id="sidepl" hidden></div>
  <div class="side-foot">
    <p id="stats">Bibliothèque vide</p>
    <button class="side-btn" id="folder"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>Dossier MP3</button>
    <button class="side-btn" id="sidetel" title="Télécommande sur téléphone"><span class="dot"></span><span id="sidetelt">Téléphone</span></button>
  </div>
</aside>
<main>
  <div id="v-head" class="vhead"><h2 class="hello" id="hello">Qu'est-ce qu'on écoute ?</h2></div>

  <div id="v-main">
  <div class="hero" id="hero">
    <form id="form">
      <div class="field">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M10 13a5 5 0 0 0 7.5.5l3-3a5 5 0 0 0-7-7l-1.7 1.7"/><path d="M14 11a5 5 0 0 0-7.5-.5l-3 3a5 5 0 0 0 7 7l1.7-1.7"/></svg>
        <input id="url" placeholder="Colle un lien YouTube ou une playlist Deezer, cherche un titre ou demande : zouk autour de 100 BPM…" autocomplete="off" spellcheck="false">
        <button type="button" class="paste" id="paste"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="8" y="2" width="8" height="4" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/></svg>Coller</button>
      </div>
      <div class="row">
        <span class="auto-q" id="qinfo"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2 12h3l3-8 4 16 3-8h7"/></svg><span></span></span>
        <div class="sp"></div>
        <button class="go" id="go" type="submit"></button>
      </div>
    </form>
    <div class="chips" id="cpchips">
      <button type="button" data-chip="entre 95 et 105 BPM">Entre 95 et 105 BPM</button>
      <button type="button" data-chip="compatible avec le morceau en cours">Compatible avec le morceau en cours</button>
      <button type="button" data-chip="mixtape de 30 min avec mes derniers titres">Mixtape de 30 min avec mes derniers titres</button>
      <span class="chip-k"><kbd>Ctrl</kbd> <kbd>K</kbd> depuis n'importe quel écran</span>
    </div>
  </div>

  <section id="cpsec" hidden>
    <div class="sh"><h2 id="cptitle">Copilote</h2><div class="sp"></div><button class="ib" id="cpclose" title="Fermer"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M6 6l12 12M18 6 6 18"/></svg></button></div>
    <p class="cpnote" id="cpnote"></p>
    <div class="cplist" id="cplist"></div>
  </section>

  <aside class="card copi" id="copi" aria-label="Suggestions du copilote">
    <h3>Le copilote a remarqué</h3>
    <div id="copibox"></div>
  </aside>

  <section id="ssec" hidden>
    <div class="sh"><h2 id="stitle">Résultats</h2><div class="sp"></div><button class="ib" id="sclose" title="Fermer les résultats"></button></div>
    <div class="list" id="sres"></div>
  </section>

  <section id="qsec" hidden>
    <div class="sh"><h2>En cours</h2><span class="count" id="qcount"></span></div>
    <div class="list" id="queue"></div>
  </section>

  <section>
    <div class="sh">
      <h2>Bibliothèque</h2><span class="count" id="hcount"></span><div class="sp"></div>
      <button class="lnk usbb" id="usbbtn" title="Copier des titres sur une clé USB ou une carte SD"></button>
      <label class="search"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg><input id="q" placeholder="Rechercher…"></label>
    </div>
    <div class="list lib" id="lib"></div>
  </section>
  </div>

  <div id="v-dj" hidden>
    <div class="vwaves"><canvas id="zwA" title="Platine A : forme d'onde zoomée, les traits marquent les temps"></canvas><canvas id="zwB" title="Platine B"></canvas></div>
    <div class="dj">
      <div class="deck" id="deckA"></div>
      <div class="deck" id="deckB"></div>
    </div>
    <div class="xfrow">
      <div class="xf"><b>A</b><input type="range" id="xf" min="0" max="1000" value="500" title="Crossfader (double-clic : centre)"><b>B</b></div>
      <div class="mixctl">
        <button class="go sm" id="automix" title="Espace"></button>
        <button class="btn-ghost recb" id="smartbtn" title="Smart Mix : pour chaque enchaînement (Auto-DJ, bouton Enchaîner, copilote), le type et la durée sont choisis selon le tempo, la tonalité et l'énergie des deux morceaux"></button>
        <div class="seg mini" id="mixlen" title="Durée de l'enchaînement">
          <button type="button" data-l="4">4 s</button><button type="button" data-l="8">8 s</button><button type="button" data-l="16">16 s</button>
        </div>
        <button class="btn-ghost recb" id="beatmix" title="Enchaînement calé : même tempo, départ sur la mesure, échange des basses"></button>
        <button class="btn-ghost recb" id="limbtn" title="Limiteur de sortie : le son ne sature jamais, même quand tu empiles sirènes et gunshots sur le morceau. Il s'allume en orange quand il travaille"></button>
        <button class="btn-ghost recb" id="recbtn"></button>
        <button class="btn-ghost recb" id="keysbtn" title="Raccourcis clavier"></button>
        <button class="btn-ghost recb" id="telbtn" title="Piloter le Mix depuis ton téléphone"></button>
      </div>
    </div>
    <div class="djbottom">
      <section class="setpanel">
        <div class="sh"><h2>Liste de soirée</h2><span class="count" id="setcount"></span><div class="sp"></div>
          <button class="lnk" id="tlbtn" title="Tracklist de soirée : les morceaux passés dans la salle, avec l'heure, à copier ou enregistrer">Tracklist</button>
          <button class="lnk" id="setsort" title="Trie la liste : dans l’ordre des fichiers, au hasard, de A à Z ou par tempo">Trier</button>
          <button class="lnk" id="setclear">Vider</button></div>
        <div class="cpmix" id="cpmix"></div>
        <div class="autorow"><button class="btn-ghost recb autodjb" id="autodj" title="Auto-DJ : enchaîne tout seul la liste de soirée (puis des morceaux compatibles)"></button>
 <button class="btn-ghost recb" id="autodir" title="Choisis un dossier de ton PC (une playlist, une soirée…) : ses morceaux deviennent la liste de soirée et l'Auto-DJ les enchaîne"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg><span>Dossier…</span></button></div>
        <div class="setprep" id="setprep" hidden><div class="pt"></div><div class="pb"><i></i></div><div class="pa"><button class="lnk" id="prepskip">Lancer sans attendre</button><button class="lnk" id="prepcancel">Annuler</button></div>
          <small>Une fois analysés, les morceaux se chargent instantanément et la lecture reste fluide.</small></div>
        <div class="setnow" id="setnow"></div>
        <div class="list setlist" id="setlist"></div>
      </section>
      <section class="djlibpanel">
        <div class="sh"><h2>Bibliothèque</h2><span class="count" id="anacount"></span><div class="sp"></div>
          <button class="lnk" id="setall" title="Ajoute à la liste de soirée tous les morceaux affichés ici (ou seulement ceux de ta recherche)">Tout ajouter à la liste</button>
          <label class="search"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg><input id="djq" placeholder="Rechercher…"></label></div>
        <div class="list" id="djlib"></div>
      </section>
    </div>
  </div>

  <div id="v-mx" hidden>
    <div class="mxgrid">
      <section class="mxmain">
        <div class="sh"><h2>Mixtape</h2><span class="count" id="mxcount"></span><div class="sp"></div>
          <button class="btn-ghost sm2" id="mxdir">Ajouter un dossier…</button>
          <button class="btn-ghost sm2" id="mxlib">Depuis la bibliothèque…</button>
          <button class="lnk" id="mxclear">Vider</button></div>
        <div id="mxana"></div>
        <div class="list mxlist" id="mxlist"></div>
      </section>
      <aside class="mxside">
        <div class="card">
          <h3>Réglages</h3>
          <div class="mxrow"><span>Ordre</span><div class="seg mini" id="mxorder"><button type="button" data-v="tempo" title="Du plus lent au plus rapide : l'énergie monte petit à petit">Tempo</button><button type="button" data-v="harmo" title="Tempo proche et tonalités compatibles">Tempo + tonalité</button><button type="button" data-v="manuel" title="L'ordre de la liste (glisser-déposer)">Mon ordre</button></div></div>
          <div class="mxrow"><span>Chaque morceau</span><div class="seg mini" id="mxdur"><button type="button" data-v="full">En entier</button><button type="button" data-v="180">≈ 3 min</button><button type="button" data-v="120">≈ 2 min</button></div></div>
          <div class="mxrow"><span>Enchaînement</span><div class="seg mini" id="mxlen"><button type="button" data-v="8">8 temps</button><button type="button" data-v="16">16 temps</button><button type="button" data-v="32">32 temps</button></div></div>
          <div class="mxrow"><span>Style</span><select id="mxstyle">
            <option value="auto">Sound system (calé ou rewind)</option>
            <option value="fade">Toujours calé (fondu sur le rythme)</option>
            <option value="rewind">Toujours rewind (wheel up)</option>
            <option value="echo">Sortie en écho</option>
            <option value="cut">Coupure + effet</option></select></div>
          <div class="mxrow"><span>Effets</span><div class="seg mini" id="mxfx"><button type="button" data-v="auto">Automatiques</button><button type="button" data-v="none">Aucun</button></div></div>
          <div class="mxrow"><span>Intro</span><select id="mxintro"></select></div>
          <div class="mxrow"><span>Volume effets</span><input type="range" id="mxfxvol" min="-18" max="0" step="1"><output id="mxfxvolv"></output></div>
        </div>
        <div class="card">
          <h3>Sons</h3>
          <p>Clique pour écouter. Tu peux ajouter tes propres sons (ton nom de sound system, des dubplates…) dans le dossier « Sons perso ».</p>
          <div class="mxsounds" id="mxsounds"></div>
          <div class="row" style="margin-top:12px;gap:10px;flex-wrap:wrap"><button class="btn-ghost" data-voixrec>🎤 Enregistrer ta voix</button><button class="btn-ghost" data-packimp>Importer un pack de sons (ZIP)</button><button class="lnk" id="mxuser">Ouvrir le dossier « Sons perso »</button></div>
        </div>
        <div class="card">
          <h3>Créer la mixtape</h3>
          <input id="mxtitle" class="mxtitle" spellcheck="false" placeholder="Nom de la mixtape">
          <div class="mxsum" id="mxsum"></div>
          <button class="go" id="mxgo" style="width:100%;justify-content:center;margin-top:12px">Créer la mixtape</button>
          <div id="mxprog"></div>
        </div>
      </aside>
    </div>
  </div>

  <div id="v-set" hidden>
    <div class="card">
      <h3>Dossier de téléchargement</h3>
      <p>Tous les nouveaux MP3 seront enregistrés ici. Les fichiers déjà téléchargés restent où ils sont.</p>
      <div class="field">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>
        <input id="dir" spellcheck="false" placeholder="D:\Musique">
        <button type="button" class="paste" id="pick">Parcourir…</button>
      </div>
      <div class="row">
        <button class="go sm" id="saveDir">Enregistrer</button>
        <button class="btn-ghost" id="openDir">Ouvrir le dossier</button>
        <div class="sp"></div>
        <button class="lnk" id="resetDir">Revenir au dossier par défaut</button>
      </div>
    </div>

    <div class="card">
      <h3>Qualité de sortie</h3>
      <p>En automatique, YT MP3 analyse la piste audio de chaque vidéo et choisit le débit MP3 le plus bas qui conserve toute sa qualité. Un débit plus élevé grossirait le fichier sans rien apporter à l'écoute.</p>
      <div class="seg" id="qmode">
        <button type="button" data-m="auto">Automatique (recommandé)</button>
        <button type="button" data-m="192">Toujours 192 kbps</button>
        <button type="button" data-m="320">Toujours 320 kbps</button>
      </div>
    </div>

    <div class="card">
      <h3>Traitement automatique</h3>
      <p>Appliqué à chaque nouveau téléchargement.</p>
      <div class="opt" data-opt="trim"><div class="ot"><b>Ne garder que la musique</b><span>Retire les passages non musicaux des clips (intro parlée, scènes, générique) repérés par la communauté SponsorBlock, ainsi que les silences en début et en fin de morceau.</span></div><div class="sw"></div></div>
      <div class="opt" data-opt="normalize"><div class="ot"><b>Volume homogène</b><span>Ramène chaque morceau au même niveau sonore (-14 LUFS, la référence de Spotify et YouTube) : plus besoin de toucher au volume entre deux titres.</span></div><div class="sw"></div></div>
      <div class="opt" data-opt="clean"><div class="ot"><b>Noms et pochettes propres</b><span>Sépare l'artiste et le titre, retire « Clip Officiel », « HD », « Lyrics »… du nom et des tags, et recadre la pochette en carré pour le téléphone et l'autoradio.</span></div><div class="sw"></div></div>
    </div>

    <div class="card" id="djcard">
      <h3>Sorties audio</h3>
      <p>Choisis où part le son de chaque partie de YT MP3. Une enceinte Bluetooth appairée à Windows (Echo Dot, JBL…) apparaît ici comme n'importe quelle sortie. En mode DJ, le bouton casque d'une platine te fait entendre le morceau suivant dans le casque pendant que la salle écoute l'autre.</p>
      <div class="outrow"><span>Lecteur</span><select id="outPlayer"></select></div>
      <div class="outrow"><span>Mix salle</span><select id="outMain"></select></div>
      <div class="outrow"><span>Mix casque</span><select id="outCue"></select></div>
      <div class="row" style="margin-top:12px"><button class="btn-ghost" id="outNames">Afficher les noms</button><span class="lbl" id="outHint"></span></div>
      <p style="margin:12px 0 0;font-size:12.5px">Windows ne donne le nom des sorties audio qu'après une autorisation d'accès au micro : il n'est jamais utilisé ni enregistré.</p>
    </div>

    <div class="card" id="plcard">
      <h3>Playlists suivies</h3>
      <p>Les nouveaux titres ajoutés à ces playlists YouTube sont téléchargés automatiquement, au démarrage puis toutes les 6 heures. Pour suivre une playlist, colle son lien dans l'onglet Convertir.</p>
      <div id="plbox"></div>
    </div>

    <div class="card" id="sepcard">
      <h3>Séparation voix / instrumental</h3>
      <p>Module optionnel basé sur Demucs (Meta) : à partir d'un MP3 de la bibliothèque, crée un fichier avec uniquement les voix et un autre avec uniquement l'instrumental. Installation unique d'environ 1,2 Go ; ensuite, compte 1 à 3 minutes par morceau selon ton processeur.</p>
      <div id="sepbox"></div>
    </div>

    <div class="card">
      <h3>Sources de recherche</h3>
      <p>Quand tu tapes une recherche, YT MP3 interroge en même temps toutes les sources activées. Un même morceau trouvé sur YouTube Music et YouTube n'apparaît qu'une fois.</p>
      <div class="opt" data-src="ytmusic"><div class="ot"><b>YouTube Music</b><span>Uniquement des morceaux officiels (pas de clips, lives ou réactions), avec artiste et titre propres. Idéal pour retrouver un titre précis.</span></div><div class="sw"></div></div>
      <div class="opt" data-src="youtube"><div class="ot"><b>YouTube</b><span>Le plus large : clips, lives, remixes, mixtapes, freestyles.</span></div><div class="sw"></div></div>
      <div class="opt" data-src="soundcloud"><div class="ot"><b>SoundCloud</b><span>Remixes, DJ sets et artistes indépendants qu'on ne trouve pas sur YouTube.</span></div><div class="sw"></div></div>
    </div>

    <div class="card">
      <h3>Connexion YouTube</h3>
      <p>Si YouTube bloque les téléchargements (erreur 403), YT MP3 peut emprunter ta session Firefox : YouTube te reconnaît alors comme un visiteur normal. Il suffit d'avoir ouvert YouTube au moins une fois dans Firefox.</p>
      <div class="seg" id="ck">
        <button type="button" data-c="aucun">Désactivée</button>
        <button type="button" data-c="firefox">Utiliser Firefox</button>
      </div>
    </div>

    <div class="card" id="updcard">
      <h3>Mises à jour de YT MP3</h3>
      <p>YT MP3 vérifie à chaque démarrage si une nouvelle version est disponible sur GitHub. La mise à jour s'installe en quelques secondes, sans aucune alerte Windows, et l'application redémarre toute seule. Ta bibliothèque et tes réglages sont conservés.</p>
      <div id="updbox"></div>
    </div>

    <div class="card">
      <h3>Moteur de conversion</h3>
      <p id="ver">yt-dlp, mis à jour automatiquement à chaque lancement.</p>
      <div class="row" style="margin-top:12px"><button class="btn-ghost" data-act="setup">Mettre à jour maintenant</button></div>
    </div>

    <div class="card" id="about">
      <h3>Versions</h3>
      <p id="aboutTxt"></p>
      <ul class="log" id="log"></ul>
    </div>
  </div>
</main>

<div class="overlay" id="ov"><div class="box" id="ovbox"></div></div>
<div class="overlay" id="keyhelp"><div class="box dlg keys">
  <h3>Raccourcis clavier de l'onglet Mix</h3>
  <div class="kgrid">
    <b>Platine A</b><b>Platine B</b>
    <span><kbd>A</kbd> lecture / pause</span><span><kbd>P</kbd> lecture / pause</span>
    <span><kbd>Z</kbd> CUE</span><span><kbd>O</kbd> CUE</span>
    <span><kbd>E</kbd> SYNC</span><span><kbd>I</kbd> SYNC</span>
    <span><kbd>1</kbd><kbd>2</kbd><kbd>3</kbd><kbd>4</kbd> hot cues</span><span><kbd>7</kbd><kbd>8</kbd><kbd>9</kbd><kbd>0</kbd> hot cues</span>
  </div>
  <p style="margin-top:14px"><kbd>Espace</kbd> enchaîner vers l'autre platine · <kbd>←</kbd> <kbd>→</kbd> crossfader · <kbd>Maj</kbd> + chiffre : effacer un hot cue (ou clic droit sur le repère)</p>
  <div class="dlg-btns"><button class="go kclose">OK</button></div>
</div></div>
<div class="overlay" id="pldlg"><div class="box dlg" id="plbox2"></div></div>
<div class="overlay" id="expdlg"><div class="box dlg wide">
  <h3 style="margin-top:0">Copier sur une clé USB</h3>
  <p>Coche les titres à copier. L'ordre de la copie est celui de la liste : pratique pour un autoradio qui lit les fichiers dans l'ordre.</p>
  <div class="expre"><button class="btn-ghost" data-ex="all">Tout</button><button class="btn-ghost" data-ex="set">Liste de soirée</button><button class="btn-ghost" data-ex="none">Aucun</button></div>
  <div class="exlist" id="exlist"></div>
  <div class="exsum" id="exsum"></div>
  <label class="chk"><input type="checkbox" id="exnum" checked><span>Numéroter les fichiers<small>(01 - …, 02 - … : garde l'ordre sur tous les lecteurs)</small></span></label>
  <label class="chk"><input type="checkbox" id="exascii"><span>Noms sans accents<small>(pour les vieux autoradios)</small></span></label>
  <div class="exdest"><input id="exdir" spellcheck="false" placeholder="Ex. E:\"><button class="btn-ghost" id="expick">Choisir…</button></div>
  <div id="exprog"></div>
  <div class="dlg-btns"><button class="btn-ghost" id="exclose">Fermer</button><button class="go" id="exgo">Copier</button></div>
</div></div>
<div class="overlay askov" id="askdlg"><div class="box dlg" id="askbox"></div></div>
<div class="overlay" id="tldlg"><div class="box dlg wide">
  <h3 style="margin-top:0">Tracklist de soirée</h3>
  <p>Chaque morceau qui passe dans la salle plus de 20 secondes est noté ici, avec l'heure. Copie-la pour une description YouTube ou Mixcloud, ou garde-la en fichier texte.</p>
  <div class="mxrow"><span>Soirée</span><select id="tlsess"></select></div>
  <div class="mxrow"><span>Minutage</span><div class="seg mini" id="tlorig"><button type="button" data-v="first" class="on">Depuis le 1er titre</button><button type="button" data-v="rec">Depuis l'enregistrement</button><button type="button" data-v="clock">Heure</button></div></div>
  <pre class="tltxt" id="tltxt"></pre>
  <div class="dlg-btns"><button class="lnk" id="tlnew" style="margin-right:auto" title="Les prochains morceaux iront dans une nouvelle tracklist">Nouvelle soirée</button><button class="btn-ghost" id="tlclose">Fermer</button><button class="btn-ghost" id="tlsave">Enregistrer en .txt</button><button class="go" id="tlcopy">Copier</button></div>
</div></div>
<svg width="0" height="0" style="position:absolute"><defs><radialGradient id="knobg" cx="40%" cy="35%" r="70%"><stop offset="0" stop-color="#5b606d"/><stop offset=".6" stop-color="#2c2f37"/><stop offset="1" stop-color="#1b1d23"/></radialGradient></defs></svg>
<div class="overlay" id="cmddlg"><div class="box cmd">
  <div class="cmd-in"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z"/></svg><input id="cmdq" placeholder="Un titre, « 100 BPM », « charge … sur B », « mixtape de 30 min »…" autocomplete="off" spellcheck="false"><kbd>Échap</kbd></div>
  <div class="cplist" id="cmdlist"></div>
  <p class="cmd-help">Entrée lance la demande. Exemples : <em>joue kompa love</em> · <em>charge soleil sur B</em> · <em>sépare la voix de …</em> · <em>compatible avec 8A</em></p>
</div></div>
<div class="overlay" id="teldlg"><div class="box dlg">
  <h3 style="margin-top:0">Télécommande sur téléphone</h3>
  <p>Pilote les platines, le crossfader, les pads et charge des morceaux depuis ton téléphone, connecté au même Wi-Fi que ce PC.</p>
  <div class="opt" id="telopt" style="border-top:0;margin-top:6px"><div class="ot"><b>Activer la télécommande</b><span>Accessible uniquement avec le lien secret du QR code.</span></div><div class="sw"></div></div>
  <div id="telbox"></div>
  <div class="dlg-btns"><button class="lnk" id="telnew" style="margin-right:auto">Nouveau lien secret</button><button class="go" id="telclose">Fermer</button></div>
</div></div>
<div class="overlay" id="smpdlg"><div class="box dlg wide">
  <h3 style="margin-top:0" id="smpdlgt">Choisir un sample</h3>
  <div class="exdest" style="margin-top:10px"><input id="smpq" placeholder="Rechercher un son…" spellcheck="false"></div>
  <div class="exlist" id="smplist" style="max-height:380px"></div>
  <div class="dlg-btns"><button class="btn-ghost" data-packimp style="margin-right:auto">Importer des sons…</button><button class="btn-ghost" id="smpclose">Annuler</button></div>
</div></div>
<div class="overlay" id="voixdlg"><div class="box dlg wide">
  <h3 style="margin-top:0">Ta voix, tes dubplates</h3>
  <p>Ton « Pull up my selecta ! », le nom de ton sound system, une dédicace… au micro, ou tape le texte et une voix Windows le dit pour toi. YT MP3 ajoute les effets et le range dans tes sons (sampler et Mixtape).</p>
  <div class="seg mini" id="vxmode" style="margin-top:12px"><button type="button" data-v="mic" class="on">🎤 Au micro</button><button type="button" data-v="txt">⌨ Au clavier</button></div>
  <div class="vxrec" id="vxmic"><button class="vxbtn" id="vxbtn">● ENREGISTRER</button><div class="vxlvl"><i id="vxlvl"></i></div><div class="vxt" id="vxt">15 secondes maximum</div></div>
  <div id="vxtxtbox" hidden>
    <textarea id="vxtxt" class="vxtxt" maxlength="200" rows="2" spellcheck="false" placeholder="Big up Guillaume ! Pull up selecta, wheel and come again !"></textarea>
    <div class="mxrow"><span>Voix</span><select id="vxvoice" class="vxsel"></select></div>
    <div class="mxrow"><span>Débit</span><div class="seg mini" id="vxrate"><button type="button" data-v="-3">Posé</button><button type="button" data-v="0" class="on">Normal</button><button type="button" data-v="3">Rapide</button></div>
      <button class="go sm" id="vxsay" style="margin:0 0 0 auto;align-self:center">Faire parler</button></div>
    <div class="vxt" id="vxtt" style="margin-top:6px">Astuce : une voix anglaise prononce mieux le jargon dancehall</div>
  </div>
  <div class="mxrow" style="margin-top:16px"><span>Effet</span><div class="seg mini" id="vxfx"><button type="button" data-v="sound" class="on">Sound system</button><button type="button" data-v="megaphone">Mégaphone</button><button type="button" data-v="grosse">Grosse voix</button><button type="button" data-v="naturel">Naturel</button></div></div>
  <div class="mxrow"><span>Nom</span><input id="vxname" class="mxtitle" style="margin:0" placeholder="Pull up selecta" spellcheck="false"></div>
  <div class="dlg-btns"><button class="btn-ghost" id="vxplay" disabled>▶ Écouter</button><button class="btn-ghost" id="vxclose">Fermer</button><button class="go" id="vxkeep" disabled>Garder ce son</button></div>
</div></div>
<div class="overlay" id="loaddlg"><div class="box dlg">
  <div class="dlg-ic warn"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 9v4M12 17h.01"/><path d="M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z"/></svg></div>
  <h3 id="ldTitle"></h3>
  <p id="ldSub"></p>
  <div class="dlg-choice" id="ldBtns"></div>
</div></div>
<div class="overlay" id="mxlibdlg"><div class="box dlg wide">
  <h3 style="margin-top:0">Ajouter depuis la bibliothèque</h3>
  <p>Coche des artistes entiers ou des titres un par un.</p>
  <div class="exdest" style="margin-top:12px"><input id="mxlq" placeholder="Rechercher un artiste ou un titre…" spellcheck="false"></div>
  <div class="exlist" id="mxllist" style="max-height:340px"></div>
  <div class="dlg-btns"><span class="lbl" id="mxlsum" style="margin-right:auto"></span><button class="btn-ghost" id="mxlclose">Annuler</button><button class="go" id="mxladd">Ajouter</button></div>
</div></div>
<div class="overlay" id="upddlg"><div class="box dlg">
  <div class="dlg-ic"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12"/><path d="m7 10 5 5 5-5"/><path d="M5 21h14"/></svg></div>
  <h3 id="dlgTitle"></h3>
  <p id="dlgSub"></p>
  <ul class="dlg-notes" id="dlgNotes"></ul>
  <div class="dlg-btns"><button class="btn-ghost" id="dlgLater">Plus tard</button><button class="go" id="dlgGo"></button></div>
</div></div>
<div class="overlay" id="down"><div class="box">
  <div class="spin"></div>
  <h3>YT MP3 s'est arrêté</h3>
  <p id="downMsg">Le moteur de l'application ne répond plus (par exemple après une mise en veille du PC). Tes fichiers et ta bibliothèque ne sont pas touchés.</p>
  <button class="go" id="relaunch">Relancer YT MP3</button>
  <p style="margin-top:12px;font-size:12.5px">Tu peux aussi fermer cette fenêtre et relancer YT MP3 depuis le bureau.</p>
</div></div>
<div class="player" id="player" hidden>
  <div class="pl-left">
    <div class="pl-cover" id="plCover"></div>
    <div class="pl-meta"><div class="t" id="plTitle"></div><div class="s" id="plSub"></div></div>
  </div>
  <div class="pl-center">
    <div class="pl-ctrl">
      <button class="ib" id="plShuffle" title="Lecture aléatoire"></button>
      <button class="ib" id="plPrev" title="Précédent"></button>
      <button class="pl-play" id="plPlay" title="Lecture / pause (Espace)"></button>
      <button class="ib" id="plNext" title="Suivant"></button>
      <button class="ib" id="plRepeat" title="Répéter"></button>
    </div>
    <div class="pl-seek"><span id="plCur">0:00</span><input type="range" id="plSeek" min="0" max="1000" value="0"><span id="plDur">0:00</span></div>
  </div>
  <div class="pl-right">
    <div class="seg mini" id="plStem" title="Piste">
      <button type="button" data-s="orig">Original</button><button type="button" data-s="voix">Voix</button><button type="button" data-s="instru">Instru</button>
    </div>
    <button class="ib fade" id="plFade" title="Fondu enchaîné de 6 secondes entre les morceaux"></button>
    <button class="ib" id="plMute" title="Couper le son"></button>
    <input type="range" id="plVol" min="0" max="100" value="80">
  </div>
</div>

<div class="toasts" id="toasts"></div>

<script>/* QR Code Generator for JavaScript, Copyright (c) 2009 Kazuhiko Arase, licence MIT */
// Copyright (c) 2009 Kazuhiko Arase
// Licensed under the MIT license:
var qrcode=function(){var t=function(t,r){var e=t,n=g[r],o=null,i=0,a=null,u=[],f={},c=function(t,r){o=function(t){for(var r=new Array(t),e=0;e<t;e+=1){r[e]=new Array(t);for(var n=0;n<t;n+=1)r[e][n]=null}return r}(i=4*e+17),l(0,0),l(i-7,0),l(0,i-7),s(),h(),d(t,r),e>=7&&v(t),null==a&&(a=p(e,n,u)),w(a,r)},l=function(t,r){for(var e=-1;e<=7;e+=1)if(!(t+e<=-1||i<=t+e))for(var n=-1;n<=7;n+=1)r+n<=-1||i<=r+n||(o[t+e][r+n]=0<=e&&e<=6&&(0==n||6==n)||0<=n&&n<=6&&(0==e||6==e)||2<=e&&e<=4&&2<=n&&n<=4)},h=function(){for(var t=8;t<i-8;t+=1)null==o[t][6]&&(o[t][6]=t%2==0);for(var r=8;r<i-8;r+=1)null==o[6][r]&&(o[6][r]=r%2==0)},s=function(){for(var t=B.getPatternPosition(e),r=0;r<t.length;r+=1)for(var n=0;n<t.length;n+=1){var i=t[r],a=t[n];if(null==o[i][a])for(var u=-2;u<=2;u+=1)for(var f=-2;f<=2;f+=1)o[i+u][a+f]=-2==u||2==u||-2==f||2==f||0==u&&0==f}},v=function(t){for(var r=B.getBCHTypeNumber(e),n=0;n<18;n+=1){var a=!t&&1==(r>>n&1);o[Math.floor(n/3)][n%3+i-8-3]=a}for(n=0;n<18;n+=1){a=!t&&1==(r>>n&1);o[n%3+i-8-3][Math.floor(n/3)]=a}},d=function(t,r){for(var e=n<<3|r,a=B.getBCHTypeInfo(e),u=0;u<15;u+=1){var f=!t&&1==(a>>u&1);u<6?o[u][8]=f:u<8?o[u+1][8]=f:o[i-15+u][8]=f}for(u=0;u<15;u+=1){f=!t&&1==(a>>u&1);u<8?o[8][i-u-1]=f:u<9?o[8][15-u-1+1]=f:o[8][15-u-1]=f}o[i-8][8]=!t},w=function(t,r){for(var e=-1,n=i-1,a=7,u=0,f=B.getMaskFunction(r),c=i-1;c>0;c-=2)for(6==c&&(c-=1);;){for(var g=0;g<2;g+=1)if(null==o[n][c-g]){var l=!1;u<t.length&&(l=1==(t[u]>>>a&1)),f(n,c-g)&&(l=!l),o[n][c-g]=l,-1==(a-=1)&&(u+=1,a=7)}if((n+=e)<0||i<=n){n-=e,e=-e;break}}},p=function(t,r,e){for(var n=A.getRSBlocks(t,r),o=b(),i=0;i<e.length;i+=1){var a=e[i];o.put(a.getMode(),4),o.put(a.getLength(),B.getLengthInBits(a.getMode(),t)),a.write(o)}var u=0;for(i=0;i<n.length;i+=1)u+=n[i].dataCount;if(o.getLengthInBits()>8*u)throw"code length overflow. ("+o.getLengthInBits()+">"+8*u+")";for(o.getLengthInBits()+4<=8*u&&o.put(0,4);o.getLengthInBits()%8!=0;)o.putBit(!1);for(;!(o.getLengthInBits()>=8*u||(o.put(236,8),o.getLengthInBits()>=8*u));)o.put(17,8);return function(t,r){for(var e=0,n=0,o=0,i=new Array(r.length),a=new Array(r.length),u=0;u<r.length;u+=1){var f=r[u].dataCount,c=r[u].totalCount-f;n=Math.max(n,f),o=Math.max(o,c),i[u]=new Array(f);for(var g=0;g<i[u].length;g+=1)i[u][g]=255&t.getBuffer()[g+e];e+=f;var l=B.getErrorCorrectPolynomial(c),h=k(i[u],l.getLength()-1).mod(l);for(a[u]=new Array(l.getLength()-1),g=0;g<a[u].length;g+=1){var s=g+h.getLength()-a[u].length;a[u][g]=s>=0?h.getAt(s):0}}var v=0;for(g=0;g<r.length;g+=1)v+=r[g].totalCount;var d=new Array(v),w=0;for(g=0;g<n;g+=1)for(u=0;u<r.length;u+=1)g<i[u].length&&(d[w]=i[u][g],w+=1);for(g=0;g<o;g+=1)for(u=0;u<r.length;u+=1)g<a[u].length&&(d[w]=a[u][g],w+=1);return d}(o,n)};f.addData=function(t,r){var e=null;switch(r=r||"Byte"){case"Numeric":e=M(t);break;case"Alphanumeric":e=x(t);break;case"Byte":e=m(t);break;case"Kanji":e=L(t);break;default:throw"mode:"+r}u.push(e),a=null},f.isDark=function(t,r){if(t<0||i<=t||r<0||i<=r)throw t+","+r;return o[t][r]},f.getModuleCount=function(){return i},f.make=function(){if(e<1){for(var t=1;t<40;t++){for(var r=A.getRSBlocks(t,n),o=b(),i=0;i<u.length;i++){var a=u[i];o.put(a.getMode(),4),o.put(a.getLength(),B.getLengthInBits(a.getMode(),t)),a.write(o)}var g=0;for(i=0;i<r.length;i++)g+=r[i].dataCount;if(o.getLengthInBits()<=8*g)break}e=t}c(!1,function(){for(var t=0,r=0,e=0;e<8;e+=1){c(!0,e);var n=B.getLostPoint(f);(0==e||t>n)&&(t=n,r=e)}return r}())},f.createTableTag=function(t,r){t=t||2;var e="";e+='<table style="',e+=" border-width: 0px; border-style: none;",e+=" border-collapse: collapse;",e+=" padding: 0px; margin: "+(r=void 0===r?4*t:r)+"px;",e+='">',e+="<tbody>";for(var n=0;n<f.getModuleCount();n+=1){e+="<tr>";for(var o=0;o<f.getModuleCount();o+=1)e+='<td style="',e+=" border-width: 0px; border-style: none;",e+=" border-collapse: collapse;",e+=" padding: 0px; margin: 0px;",e+=" width: "+t+"px;",e+=" height: "+t+"px;",e+=" background-color: ",e+=f.isDark(n,o)?"#000000":"#ffffff",e+=";",e+='"/>';e+="</tr>"}return e+="</tbody>",e+="</table>"},f.createSvgTag=function(t,r,e,n){var o={};"object"==typeof arguments[0]&&(t=(o=arguments[0]).cellSize,r=o.margin,e=o.alt,n=o.title),t=t||2,r=void 0===r?4*t:r,(e="string"==typeof e?{text:e}:e||{}).text=e.text||null,e.id=e.text?e.id||"qrcode-description":null,(n="string"==typeof n?{text:n}:n||{}).text=n.text||null,n.id=n.text?n.id||"qrcode-title":null;var i,a,u,c,g=f.getModuleCount()*t+2*r,l="";for(c="l"+t+",0 0,"+t+" -"+t+",0 0,-"+t+"z ",l+='<svg version="1.1" xmlns="http://www.w3.org/2000/svg"',l+=o.scalable?"":' width="'+g+'px" height="'+g+'px"',l+=' viewBox="0 0 '+g+" "+g+'" ',l+=' preserveAspectRatio="xMinYMin meet"',l+=n.text||e.text?' role="img" aria-labelledby="'+y([n.id,e.id].join(" ").trim())+'"':"",l+=">",l+=n.text?'<title id="'+y(n.id)+'">'+y(n.text)+"</title>":"",l+=e.text?'<description id="'+y(e.id)+'">'+y(e.text)+"</description>":"",l+='<rect width="100%" height="100%" fill="white" cx="0" cy="0"/>',l+='<path d="',a=0;a<f.getModuleCount();a+=1)for(u=a*t+r,i=0;i<f.getModuleCount();i+=1)f.isDark(a,i)&&(l+="M"+(i*t+r)+","+u+c);return l+='" stroke="transparent" fill="black"/>',l+="</svg>"},f.createDataURL=function(t,r){t=t||2,r=void 0===r?4*t:r;var e=f.getModuleCount()*t+2*r,n=r,o=e-r;return I(e,e,(function(r,e){if(n<=r&&r<o&&n<=e&&e<o){var i=Math.floor((r-n)/t),a=Math.floor((e-n)/t);return f.isDark(a,i)?0:1}return 1}))},f.createImgTag=function(t,r,e){t=t||2,r=void 0===r?4*t:r;var n=f.getModuleCount()*t+2*r,o="";return o+="<img",o+=' src="',o+=f.createDataURL(t,r),o+='"',o+=' width="',o+=n,o+='"',o+=' height="',o+=n,o+='"',e&&(o+=' alt="',o+=y(e),o+='"'),o+="/>"};var y=function(t){for(var r="",e=0;e<t.length;e+=1){var n=t.charAt(e);switch(n){case"<":r+="&lt;";break;case">":r+="&gt;";break;case"&":r+="&amp;";break;case'"':r+="&quot;";break;default:r+=n}}return r};return f.createASCII=function(t,r){if((t=t||1)<2)return function(t){t=void 0===t?2:t;var r,e,n,o,i,a=1*f.getModuleCount()+2*t,u=t,c=a-t,g={"██":"█","█ ":"▀"," █":"▄","  ":" "},l={"██":"▀","█ ":"▀"," █":" ","  ":" "},h="";for(r=0;r<a;r+=2){for(n=Math.floor((r-u)/1),o=Math.floor((r+1-u)/1),e=0;e<a;e+=1)i="█",u<=e&&e<c&&u<=r&&r<c&&f.isDark(n,Math.floor((e-u)/1))&&(i=" "),u<=e&&e<c&&u<=r+1&&r+1<c&&f.isDark(o,Math.floor((e-u)/1))?i+=" ":i+="█",h+=t<1&&r+1>=c?l[i]:g[i];h+="\n"}return a%2&&t>0?h.substring(0,h.length-a-1)+Array(a+1).join("▀"):h.substring(0,h.length-1)}(r);t-=1,r=void 0===r?2*t:r;var e,n,o,i,a=f.getModuleCount()*t+2*r,u=r,c=a-r,g=Array(t+1).join("██"),l=Array(t+1).join("  "),h="",s="";for(e=0;e<a;e+=1){for(o=Math.floor((e-u)/t),s="",n=0;n<a;n+=1)i=1,u<=n&&n<c&&u<=e&&e<c&&f.isDark(o,Math.floor((n-u)/t))&&(i=0),s+=i?g:l;for(o=0;o<t;o+=1)h+=s+"\n"}return h.substring(0,h.length-1)},f.renderTo2dContext=function(t,r){r=r||2;for(var e=f.getModuleCount(),n=0;n<e;n++)for(var o=0;o<e;o++)t.fillStyle=f.isDark(n,o)?"black":"white",t.fillRect(n*r,o*r,r,r)},f};t.stringToBytes=(t.stringToBytesFuncs={default:function(t){for(var r=[],e=0;e<t.length;e+=1){var n=t.charCodeAt(e);r.push(255&n)}return r}}).default,t.createStringToBytes=function(t,r){var e=function(){for(var e=S(t),n=function(){var t=e.read();if(-1==t)throw"eof";return t},o=0,i={};;){var a=e.read();if(-1==a)break;var u=n(),f=n()<<8|n();i[String.fromCharCode(a<<8|u)]=f,o+=1}if(o!=r)throw o+" != "+r;return i}(),n="?".charCodeAt(0);return function(t){for(var r=[],o=0;o<t.length;o+=1){var i=t.charCodeAt(o);if(i<128)r.push(i);else{var a=e[t.charAt(o)];"number"==typeof a?(255&a)==a?r.push(a):(r.push(a>>>8),r.push(255&a)):r.push(n)}}return r}};var r,e,n,o,i,a=1,u=2,f=4,c=8,g={L:1,M:0,Q:3,H:2},l=0,h=1,s=2,v=3,d=4,w=5,p=6,y=7,B=(r=[[],[6,18],[6,22],[6,26],[6,30],[6,34],[6,22,38],[6,24,42],[6,26,46],[6,28,50],[6,30,54],[6,32,58],[6,34,62],[6,26,46,66],[6,26,48,70],[6,26,50,74],[6,30,54,78],[6,30,56,82],[6,30,58,86],[6,34,62,90],[6,28,50,72,94],[6,26,50,74,98],[6,30,54,78,102],[6,28,54,80,106],[6,32,58,84,110],[6,30,58,86,114],[6,34,62,90,118],[6,26,50,74,98,122],[6,30,54,78,102,126],[6,26,52,78,104,130],[6,30,56,82,108,134],[6,34,60,86,112,138],[6,30,58,86,114,142],[6,34,62,90,118,146],[6,30,54,78,102,126,150],[6,24,50,76,102,128,154],[6,28,54,80,106,132,158],[6,32,58,84,110,136,162],[6,26,54,82,110,138,166],[6,30,58,86,114,142,170]],e=1335,n=7973,i=function(t){for(var r=0;0!=t;)r+=1,t>>>=1;return r},(o={}).getBCHTypeInfo=function(t){for(var r=t<<10;i(r)-i(e)>=0;)r^=e<<i(r)-i(e);return 21522^(t<<10|r)},o.getBCHTypeNumber=function(t){for(var r=t<<12;i(r)-i(n)>=0;)r^=n<<i(r)-i(n);return t<<12|r},o.getPatternPosition=function(t){return r[t-1]},o.getMaskFunction=function(t){switch(t){case l:return function(t,r){return(t+r)%2==0};case h:return function(t,r){return t%2==0};case s:return function(t,r){return r%3==0};case v:return function(t,r){return(t+r)%3==0};case d:return function(t,r){return(Math.floor(t/2)+Math.floor(r/3))%2==0};case w:return function(t,r){return t*r%2+t*r%3==0};case p:return function(t,r){return(t*r%2+t*r%3)%2==0};case y:return function(t,r){return(t*r%3+(t+r)%2)%2==0};default:throw"bad maskPattern:"+t}},o.getErrorCorrectPolynomial=function(t){for(var r=k([1],0),e=0;e<t;e+=1)r=r.multiply(k([1,C.gexp(e)],0));return r},o.getLengthInBits=function(t,r){if(1<=r&&r<10)switch(t){case a:return 10;case u:return 9;case f:case c:return 8;default:throw"mode:"+t}else if(r<27)switch(t){case a:return 12;case u:return 11;case f:return 16;case c:return 10;default:throw"mode:"+t}else{if(!(r<41))throw"type:"+r;switch(t){case a:return 14;case u:return 13;case f:return 16;case c:return 12;default:throw"mode:"+t}}},o.getLostPoint=function(t){for(var r=t.getModuleCount(),e=0,n=0;n<r;n+=1)for(var o=0;o<r;o+=1){for(var i=0,a=t.isDark(n,o),u=-1;u<=1;u+=1)if(!(n+u<0||r<=n+u))for(var f=-1;f<=1;f+=1)o+f<0||r<=o+f||0==u&&0==f||a==t.isDark(n+u,o+f)&&(i+=1);i>5&&(e+=3+i-5)}for(n=0;n<r-1;n+=1)for(o=0;o<r-1;o+=1){var c=0;t.isDark(n,o)&&(c+=1),t.isDark(n+1,o)&&(c+=1),t.isDark(n,o+1)&&(c+=1),t.isDark(n+1,o+1)&&(c+=1),0!=c&&4!=c||(e+=3)}for(n=0;n<r;n+=1)for(o=0;o<r-6;o+=1)t.isDark(n,o)&&!t.isDark(n,o+1)&&t.isDark(n,o+2)&&t.isDark(n,o+3)&&t.isDark(n,o+4)&&!t.isDark(n,o+5)&&t.isDark(n,o+6)&&(e+=40);for(o=0;o<r;o+=1)for(n=0;n<r-6;n+=1)t.isDark(n,o)&&!t.isDark(n+1,o)&&t.isDark(n+2,o)&&t.isDark(n+3,o)&&t.isDark(n+4,o)&&!t.isDark(n+5,o)&&t.isDark(n+6,o)&&(e+=40);var g=0;for(o=0;o<r;o+=1)for(n=0;n<r;n+=1)t.isDark(n,o)&&(g+=1);return e+=Math.abs(100*g/r/r-50)/5*10},o),C=function(){for(var t=new Array(256),r=new Array(256),e=0;e<8;e+=1)t[e]=1<<e;for(e=8;e<256;e+=1)t[e]=t[e-4]^t[e-5]^t[e-6]^t[e-8];for(e=0;e<255;e+=1)r[t[e]]=e;var n={glog:function(t){if(t<1)throw"glog("+t+")";return r[t]},gexp:function(r){for(;r<0;)r+=255;for(;r>=256;)r-=255;return t[r]}};return n}();function k(t,r){if(void 0===t.length)throw t.length+"/"+r;var e=function(){for(var e=0;e<t.length&&0==t[e];)e+=1;for(var n=new Array(t.length-e+r),o=0;o<t.length-e;o+=1)n[o]=t[o+e];return n}(),n={getAt:function(t){return e[t]},getLength:function(){return e.length},multiply:function(t){for(var r=new Array(n.getLength()+t.getLength()-1),e=0;e<n.getLength();e+=1)for(var o=0;o<t.getLength();o+=1)r[e+o]^=C.gexp(C.glog(n.getAt(e))+C.glog(t.getAt(o)));return k(r,0)},mod:function(t){if(n.getLength()-t.getLength()<0)return n;for(var r=C.glog(n.getAt(0))-C.glog(t.getAt(0)),e=new Array(n.getLength()),o=0;o<n.getLength();o+=1)e[o]=n.getAt(o);for(o=0;o<t.getLength();o+=1)e[o]^=C.gexp(C.glog(t.getAt(o))+r);return k(e,0).mod(t)}};return n}var A=function(){var t=[[1,26,19],[1,26,16],[1,26,13],[1,26,9],[1,44,34],[1,44,28],[1,44,22],[1,44,16],[1,70,55],[1,70,44],[2,35,17],[2,35,13],[1,100,80],[2,50,32],[2,50,24],[4,25,9],[1,134,108],[2,67,43],[2,33,15,2,34,16],[2,33,11,2,34,12],[2,86,68],[4,43,27],[4,43,19],[4,43,15],[2,98,78],[4,49,31],[2,32,14,4,33,15],[4,39,13,1,40,14],[2,121,97],[2,60,38,2,61,39],[4,40,18,2,41,19],[4,40,14,2,41,15],[2,146,116],[3,58,36,2,59,37],[4,36,16,4,37,17],[4,36,12,4,37,13],[2,86,68,2,87,69],[4,69,43,1,70,44],[6,43,19,2,44,20],[6,43,15,2,44,16],[4,101,81],[1,80,50,4,81,51],[4,50,22,4,51,23],[3,36,12,8,37,13],[2,116,92,2,117,93],[6,58,36,2,59,37],[4,46,20,6,47,21],[7,42,14,4,43,15],[4,133,107],[8,59,37,1,60,38],[8,44,20,4,45,21],[12,33,11,4,34,12],[3,145,115,1,146,116],[4,64,40,5,65,41],[11,36,16,5,37,17],[11,36,12,5,37,13],[5,109,87,1,110,88],[5,65,41,5,66,42],[5,54,24,7,55,25],[11,36,12,7,37,13],[5,122,98,1,123,99],[7,73,45,3,74,46],[15,43,19,2,44,20],[3,45,15,13,46,16],[1,135,107,5,136,108],[10,74,46,1,75,47],[1,50,22,15,51,23],[2,42,14,17,43,15],[5,150,120,1,151,121],[9,69,43,4,70,44],[17,50,22,1,51,23],[2,42,14,19,43,15],[3,141,113,4,142,114],[3,70,44,11,71,45],[17,47,21,4,48,22],[9,39,13,16,40,14],[3,135,107,5,136,108],[3,67,41,13,68,42],[15,54,24,5,55,25],[15,43,15,10,44,16],[4,144,116,4,145,117],[17,68,42],[17,50,22,6,51,23],[19,46,16,6,47,17],[2,139,111,7,140,112],[17,74,46],[7,54,24,16,55,25],[34,37,13],[4,151,121,5,152,122],[4,75,47,14,76,48],[11,54,24,14,55,25],[16,45,15,14,46,16],[6,147,117,4,148,118],[6,73,45,14,74,46],[11,54,24,16,55,25],[30,46,16,2,47,17],[8,132,106,4,133,107],[8,75,47,13,76,48],[7,54,24,22,55,25],[22,45,15,13,46,16],[10,142,114,2,143,115],[19,74,46,4,75,47],[28,50,22,6,51,23],[33,46,16,4,47,17],[8,152,122,4,153,123],[22,73,45,3,74,46],[8,53,23,26,54,24],[12,45,15,28,46,16],[3,147,117,10,148,118],[3,73,45,23,74,46],[4,54,24,31,55,25],[11,45,15,31,46,16],[7,146,116,7,147,117],[21,73,45,7,74,46],[1,53,23,37,54,24],[19,45,15,26,46,16],[5,145,115,10,146,116],[19,75,47,10,76,48],[15,54,24,25,55,25],[23,45,15,25,46,16],[13,145,115,3,146,116],[2,74,46,29,75,47],[42,54,24,1,55,25],[23,45,15,28,46,16],[17,145,115],[10,74,46,23,75,47],[10,54,24,35,55,25],[19,45,15,35,46,16],[17,145,115,1,146,116],[14,74,46,21,75,47],[29,54,24,19,55,25],[11,45,15,46,46,16],[13,145,115,6,146,116],[14,74,46,23,75,47],[44,54,24,7,55,25],[59,46,16,1,47,17],[12,151,121,7,152,122],[12,75,47,26,76,48],[39,54,24,14,55,25],[22,45,15,41,46,16],[6,151,121,14,152,122],[6,75,47,34,76,48],[46,54,24,10,55,25],[2,45,15,64,46,16],[17,152,122,4,153,123],[29,74,46,14,75,47],[49,54,24,10,55,25],[24,45,15,46,46,16],[4,152,122,18,153,123],[13,74,46,32,75,47],[48,54,24,14,55,25],[42,45,15,32,46,16],[20,147,117,4,148,118],[40,75,47,7,76,48],[43,54,24,22,55,25],[10,45,15,67,46,16],[19,148,118,6,149,119],[18,75,47,31,76,48],[34,54,24,34,55,25],[20,45,15,61,46,16]],r=function(t,r){var e={};return e.totalCount=t,e.dataCount=r,e},e={};return e.getRSBlocks=function(e,n){var o=function(r,e){switch(e){case g.L:return t[4*(r-1)+0];case g.M:return t[4*(r-1)+1];case g.Q:return t[4*(r-1)+2];case g.H:return t[4*(r-1)+3];default:return}}(e,n);if(void 0===o)throw"bad rs block @ typeNumber:"+e+"/errorCorrectionLevel:"+n;for(var i=o.length/3,a=[],u=0;u<i;u+=1)for(var f=o[3*u+0],c=o[3*u+1],l=o[3*u+2],h=0;h<f;h+=1)a.push(r(c,l));return a},e}(),b=function(){var t=[],r=0,e={getBuffer:function(){return t},getAt:function(r){var e=Math.floor(r/8);return 1==(t[e]>>>7-r%8&1)},put:function(t,r){for(var n=0;n<r;n+=1)e.putBit(1==(t>>>r-n-1&1))},getLengthInBits:function(){return r},putBit:function(e){var n=Math.floor(r/8);t.length<=n&&t.push(0),e&&(t[n]|=128>>>r%8),r+=1}};return e},M=function(t){var r=a,e=t,n={getMode:function(){return r},getLength:function(t){return e.length},write:function(t){for(var r=e,n=0;n+2<r.length;)t.put(o(r.substring(n,n+3)),10),n+=3;n<r.length&&(r.length-n==1?t.put(o(r.substring(n,n+1)),4):r.length-n==2&&t.put(o(r.substring(n,n+2)),7))}},o=function(t){for(var r=0,e=0;e<t.length;e+=1)r=10*r+i(t.charAt(e));return r},i=function(t){if("0"<=t&&t<="9")return t.charCodeAt(0)-"0".charCodeAt(0);throw"illegal char :"+t};return n},x=function(t){var r=u,e=t,n={getMode:function(){return r},getLength:function(t){return e.length},write:function(t){for(var r=e,n=0;n+1<r.length;)t.put(45*o(r.charAt(n))+o(r.charAt(n+1)),11),n+=2;n<r.length&&t.put(o(r.charAt(n)),6)}},o=function(t){if("0"<=t&&t<="9")return t.charCodeAt(0)-"0".charCodeAt(0);if("A"<=t&&t<="Z")return t.charCodeAt(0)-"A".charCodeAt(0)+10;switch(t){case" ":return 36;case"$":return 37;case"%":return 38;case"*":return 39;case"+":return 40;case"-":return 41;case".":return 42;case"/":return 43;case":":return 44;default:throw"illegal char :"+t}};return n},m=function(r){var e=f,n=t.stringToBytes(r),o={getMode:function(){return e},getLength:function(t){return n.length},write:function(t){for(var r=0;r<n.length;r+=1)t.put(n[r],8)}};return o},L=function(r){var e=c,n=t.stringToBytesFuncs.SJIS;if(!n)throw"sjis not supported.";!function(t,r){var e=n("友");if(2!=e.length||38726!=(e[0]<<8|e[1]))throw"sjis not supported."}();var o=n(r),i={getMode:function(){return e},getLength:function(t){return~~(o.length/2)},write:function(t){for(var r=o,e=0;e+1<r.length;){var n=(255&r[e])<<8|255&r[e+1];if(33088<=n&&n<=40956)n-=33088;else{if(!(57408<=n&&n<=60351))throw"illegal char at "+(e+1)+"/"+n;n-=49472}n=192*(n>>>8&255)+(255&n),t.put(n,13),e+=2}if(e<r.length)throw"illegal char at "+(e+1)}};return i},D=function(){var t=[],r={writeByte:function(r){t.push(255&r)},writeShort:function(t){r.writeByte(t),r.writeByte(t>>>8)},writeBytes:function(t,e,n){e=e||0,n=n||t.length;for(var o=0;o<n;o+=1)r.writeByte(t[o+e])},writeString:function(t){for(var e=0;e<t.length;e+=1)r.writeByte(t.charCodeAt(e))},toByteArray:function(){return t},toString:function(){var r="";r+="[";for(var e=0;e<t.length;e+=1)e>0&&(r+=","),r+=t[e];return r+="]"}};return r},S=function(t){var r=t,e=0,n=0,o=0,i={read:function(){for(;o<8;){if(e>=r.length){if(0==o)return-1;throw"unexpected end of file./"+o}var t=r.charAt(e);if(e+=1,"="==t)return o=0,-1;t.match(/^\s$/)||(n=n<<6|a(t.charCodeAt(0)),o+=6)}var i=n>>>o-8&255;return o-=8,i}},a=function(t){if(65<=t&&t<=90)return t-65;if(97<=t&&t<=122)return t-97+26;if(48<=t&&t<=57)return t-48+52;if(43==t)return 62;if(47==t)return 63;throw"c:"+t};return i},I=function(t,r,e){for(var n=function(t,r){var e=t,n=r,o=new Array(t*r),i={setPixel:function(t,r,n){o[r*e+t]=n},write:function(t){t.writeString("GIF87a"),t.writeShort(e),t.writeShort(n),t.writeByte(128),t.writeByte(0),t.writeByte(0),t.writeByte(0),t.writeByte(0),t.writeByte(0),t.writeByte(255),t.writeByte(255),t.writeByte(255),t.writeString(","),t.writeShort(0),t.writeShort(0),t.writeShort(e),t.writeShort(n),t.writeByte(0);var r=a(2);t.writeByte(2);for(var o=0;r.length-o>255;)t.writeByte(255),t.writeBytes(r,o,255),o+=255;t.writeByte(r.length-o),t.writeBytes(r,o,r.length-o),t.writeByte(0),t.writeString(";")}},a=function(t){for(var r=1<<t,e=1+(1<<t),n=t+1,i=u(),a=0;a<r;a+=1)i.add(String.fromCharCode(a));i.add(String.fromCharCode(r)),i.add(String.fromCharCode(e));var f,c,g,l=D(),h=(f=l,c=0,g=0,{write:function(t,r){if(t>>>r!=0)throw"length over";for(;c+r>=8;)f.writeByte(255&(t<<c|g)),r-=8-c,t>>>=8-c,g=0,c=0;g|=t<<c,c+=r},flush:function(){c>0&&f.writeByte(g)}});h.write(r,n);var s=0,v=String.fromCharCode(o[s]);for(s+=1;s<o.length;){var d=String.fromCharCode(o[s]);s+=1,i.contains(v+d)?v+=d:(h.write(i.indexOf(v),n),i.size()<4095&&(i.size()==1<<n&&(n+=1),i.add(v+d)),v=d)}return h.write(i.indexOf(v),n),h.write(e,n),h.flush(),l.toByteArray()},u=function(){var t={},r=0,e={add:function(n){if(e.contains(n))throw"dup key:"+n;t[n]=r,r+=1},size:function(){return r},indexOf:function(r){return t[r]},contains:function(r){return void 0!==t[r]}};return e};return i}(t,r),o=0;o<r;o+=1)for(var i=0;i<t;i+=1)n.setPixel(i,o,e(i,o));var a=D();n.write(a);for(var u=function(){var t=0,r=0,e=0,n="",o={},i=function(t){n+=String.fromCharCode(a(63&t))},a=function(t){if(t<0);else{if(t<26)return 65+t;if(t<52)return t-26+97;if(t<62)return t-52+48;if(62==t)return 43;if(63==t)return 47}throw"n:"+t};return o.writeByte=function(n){for(t=t<<8|255&n,r+=8,e+=1;r>=6;)i(t>>>r-6),r-=6},o.flush=function(){if(r>0&&(i(t<<6-r),t=0,r=0),e%3!=0)for(var o=3-e%3,a=0;a<o;a+=1)n+="="},o.toString=function(){return n},o}(),f=a.toByteArray(),c=0;c<f.length;c+=1)u.writeByte(f[c]);return u.flush(),"data:image/gif;base64,"+u};return t}();qrcode.stringToBytesFuncs["UTF-8"]=function(t){return function(t){for(var r=[],e=0;e<t.length;e++){var n=t.charCodeAt(e);n<128?r.push(n):n<2048?r.push(192|n>>6,128|63&n):n<55296||n>=57344?r.push(224|n>>12,128|n>>6&63,128|63&n):(e++,n=65536+((1023&n)<<10|1023&t.charCodeAt(e)),r.push(240|n>>18,128|n>>12&63,128|n>>6&63,128|63&n))}return r}(t)},function(t){"function"==typeof define&&define.amd?define([],t):"object"==typeof exports&&(module.exports=t())}((function(){return qrcode}));
</script>
<script>
const $ = s => document.querySelector(s);
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const I = {
  find:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="6.5"/><path d="m20 20-4.2-4.2"/></svg>',
  x:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M18 6 6 18M6 6l12 12"/></svg>',
  retry:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5"/></svg>',
  play:'<svg viewBox="0 0 24 24" fill="currentColor"><path d="M8 5.5v13a1 1 0 0 0 1.5.86l10.5-6.5a1 1 0 0 0 0-1.72L9.5 4.64A1 1 0 0 0 8 5.5z"/></svg>',
  reveal:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>',
  trash:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18M8 6V4h8v2M6 6l1 14h10l1-14"/></svg>',
  cut:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="6" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><path d="M20 4 8.12 15.88M14.47 14.48 20 20M8.12 8.12 12 12"/></svg>',
  usb:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 2h6v6H9z"/><path d="M7 8h10v9a5 5 0 0 1-10 0z"/><path d="M12 17v5"/></svg>',
  split:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v18"/><path d="M8 7v10M4 10v4M16 7v10M20 10v4"/></svg>',
  pause:'<svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="4.5" width="4" height="15" rx="1.2"/><rect x="14" y="4.5" width="4" height="15" rx="1.2"/></svg>',
  prev:'<svg viewBox="0 0 24 24" fill="currentColor"><path d="M7 5.5v13M18.5 6.3v11.4a.8.8 0 0 1-1.2.7L9 12.7a.8.8 0 0 1 0-1.4l8.3-5.7a.8.8 0 0 1 1.2.7z"/><rect x="5" y="5" width="2.4" height="14" rx="1"/></svg>',
  next:'<svg viewBox="0 0 24 24" fill="currentColor"><path d="M5.5 6.3v11.4a.8.8 0 0 0 1.2.7l8.3-5.7a.8.8 0 0 0 0-1.4L6.7 5.6a.8.8 0 0 0-1.2.7z"/><rect x="16.6" y="5" width="2.4" height="14" rx="1"/></svg>',
  shuffle:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M16 3h5v5M4 20 21 3M21 16v5h-5M15 15l6 6M4 4l5 5"/></svg>',
  repeat:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m17 2 4 4-4 4"/><path d="M3 11v-1a4 4 0 0 1 4-4h14"/><path d="m7 22-4-4 4-4"/><path d="M21 13v1a4 4 0 0 1-4 4H3"/></svg>',
  vol:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M11 5 6 9H2v6h4l5 4z"/><path d="M15.5 8.5a5 5 0 0 1 0 7M19 5a10 10 0 0 1 0 14"/></svg>',
  mute:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M11 5 6 9H2v6h4l5 4z"/><path d="m22 9-6 6M16 9l6 6"/></svg>',
  fade:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M2 18C8 18 10 6 16 6M8 18c6 0 8-12 14-12" opacity=".9"/></svg>',
  note:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg>'
};

let state = null, libKey = '', filter = '';

function ytId(u){ const m = String(u).match(/(?:v=|youtu\.be\/|shorts\/|embed\/|live\/)([\w-]{11})/); return m ? m[1] : ''; }
// Image d'un titre : miniature YouTube si c'est une vidéo YouTube, sinon l'image fournie par la source (SoundCloud…)
function coverUrl(id, img, big){
  if (img && !/ytimg\.com|youtube\.com/.test(img)) return img;
  if (id && /^[\w-]{11}$/.test(id)) return `https://i.ytimg.com/vi/${id}/${big ? 'hqdefault' : 'mqdefault'}.jpg`;
  return img || '';
}
function thumb(id, dur, play, img){
  const u = coverUrl(id, img);
  const bg = u ? `style="background-image:url('${u.replace(/'/g, '%27')}')"` : '';
  return `<div class="thumb" ${bg}>${u ? '' : `<div class="ph">${I.note}</div>`}${dur ? `<span class="dur">${esc(dur)}</span>` : ''}${play ? `<div class="play">${I.play}</div>` : ''}</div>`;
}
/* Étiquette qualité : « Opus 141 → MP3 192 kbps » quand la source est connue */
function qtag(x){
  if (x.local) return `<span class="tag" title="Morceau que tu as mis toi-même dans le dossier MP3">Ton fichier${x.quality ? ' · ' + x.quality + ' kbps' : ''}</span>`;
  if (x.auto && !x.analysed) return '';
  const src = x.srcAbr ? `${x.srcCodec ? x.srcCodec + ' ' : ''}${x.srcAbr} → ` : '';
  const title = x.srcAbr ? `Source ${x.srcCodec || ''} ${x.srcAbr} kbps : un MP3 ${x.quality} kbps en conserve toute la qualité` : '';
  const done = [x.trimmed && 'musique seule (intros et silences retirés)', x.normalized && 'volume normalisé à -14 LUFS'].filter(Boolean);
  const vol = done.length ? `<span class="tag" title="${esc('Optimisé : ' + done.join(', '))}">Optimisé</span>` : '';
  const only = '';
  return `<span class="tag ${src ? 'src' : ''}" title="${esc(title)}">${src}MP3 ${x.quality} kbps</span>${vol}${only}`;
}
function sepHtml(x){
  const sp = x.sep;
  if (sp){
    if (sp.status === 'erreur') return `<div class="sepline err">Séparation impossible : ${esc(sp.error)} <button class="lnk" data-act="sepcancel" data-id="${x.id}">Fermer</button></div>`;
    const txt = sp.status === 'attente' ? 'Séparation en attente' : sp.status === 'encodage' ? 'Création des MP3…' : `Séparation des voix… ${sp.progress} %`;
    const ind = sp.status !== 'separation' || !sp.progress;
    return `<div class="sepline">${txt}<div class="bar ${ind ? 'ind' : ''}"><i style="width:${sp.progress}%"></i></div><button class="lnk" data-act="sepcancel" data-id="${x.id}">Annuler</button></div>`;
  }
  if (x.voix || x.instru) return `<div class="stems">
    ${x.voix ? `<button class="stem" data-act="playstem" data-stem="voix" data-id="${x.id}">${I.play}Voix</button>` : ''}
    ${x.instru ? `<button class="stem" data-act="playstem" data-stem="instru" data-id="${x.id}">${I.play}Instrumental</button>` : ''}</div>`;
  return '';
}
function mb(b){ return (b/1048576).toFixed(1).replace('.', ',') + ' Mo'; }
function toast(msg, cls=''){
  const t = document.createElement('div'); t.className = 'toast ' + cls; t.textContent = msg;
  $('#toasts').appendChild(t); setTimeout(() => t.remove(), 3500);
}
// Ouvre la fenêtre Windows de choix de dossier (processus séparé) et attend la réponse sans bloquer YT MP3
async function pickDir(kind){
  const r0 = await api(kind === 'out' ? '/api/pickfolder' : '/api/pickdir', { kind });
  const n = r0.pick ? r0.pick.n : -1;
  for (let i = 0; i < 1500; i++) {
    await new Promise(r => setTimeout(r, 400));
    let s; try { s = await api('/api/state'); } catch { return ''; }
    if (!s.pick || s.pick.n !== n) return '';
    if (s.pick.status === 'fini') { render(s); return s.pick.dir || ''; }
  }
  return '';
}
/* Fenêtre de confirmation aux couleurs de l'appli (remplace les fenêtres blanches du navigateur).
   ask(titre, texte, boutons) → valeur du bouton cliqué, ou null (Échap, clic à côté) */
function ask(title, text, btns, danger, col){
  btns = btns || [{ label: 'Annuler', value: false }, { label: 'OK', value: true, kind: 'go' }];
  return new Promise(res => {
    const ov = $('#askdlg'), box = $('#askbox');
    const ic = danger ? I.trash : '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M9.5 9.2a2.6 2.6 0 0 1 5 .9c0 1.7-2.5 2.2-2.5 3.9"/><path d="M12 17h.01"/></svg>';
    box.innerHTML = `<div class="dlg-ic${danger ? ' warn' : ''}">${ic}</div><h3>${esc(title)}</h3>${text ? `<p>${esc(text).replace(/\n/g, '<br>')}</p>` : ''}
      <div class="dlg-btns${col ? ' col' : ''}">${btns.map((b, i) => `<button type="button" class="${b.kind === 'go' ? 'go' + (danger ? ' danger' : '') : 'btn-ghost'}" data-ask="${i}">${b.icon ? `<span class="ai">${b.icon}</span>` : ''}<span class="al">${esc(b.label)}${b.sub ? `<small>${esc(b.sub)}</small>` : ''}</span></button>`).join('')}</div>`;
    ov.classList.add('show');
    const done = v => { ov.classList.remove('show'); document.removeEventListener('keydown', key, true); ov.onclick = null; res(v); };
    const key = e => {
      if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); done(null); }
      else if (e.key === 'Enter') { e.preventDefault(); e.stopPropagation(); const f = document.activeElement && document.activeElement.closest && document.activeElement.closest('[data-ask]'); done(btns[f ? +f.dataset.ask : btns.findIndex(b => b.kind === 'go')]?.value ?? null); }
      else e.stopPropagation();   // pas de raccourcis du Mix pendant la question
    };
    document.addEventListener('keydown', key, true);
    ov.onclick = e => { const b = e.target.closest('[data-ask]'); if (b) done(btns[+b.dataset.ask].value); else if (e.target === ov) done(null); };
    setTimeout(() => { const g = box.querySelector('.go'); if (g) g.focus(); }, 30);
  });
}
const askYes = async (title, text, okLabel, danger) => (await ask(title, text, [{ label: 'Annuler', value: false }, { label: okLabel || 'OK', value: true, kind: 'go' }], danger)) === true;
async function api(path, body){
  let r;
  try { r = await fetch(path, body === undefined ? {} : {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)}); }
  catch { setDown(true); throw new Error('YT MP3 ne répond plus'); }
  if (!r.ok) throw new Error('Erreur ' + r.status);
  return r.json();
}


/* --- Ajout --- */
const DZ_RE = /deezer\.com\/(\w{2}(-\w{2})?\/)?(playlist|album)\/\d+|deezer\.page\.link\/|link\.deezer\.com\/|dzr\.page\.link\//;
// Retour sur la fenêtre : le moteur revérifie le dossier MP3 (fichiers ajoutés ou supprimés à la main)
let libScanAt = 0;
window.addEventListener('focus', () => { if (Date.now() - libScanAt > 15000) { libScanAt = Date.now(); api('/api/libscan', {}).catch(() => {}); } });
function extract(text){ return [...new Set((String(text).match(/https?:\/\/[^\s"'<>]+/g) || []))]; }
async function add(text){
  const urls = extract(text);
  if (!urls.length){
    if (String(text).trim()) { if (cpRun(text)) return; return search(text); }
    toast('Colle un lien ou tape une recherche', 'err'); return;
  }
  if (urls.length === 1 && (/youtu.*[?&]list=[\w-]+/.test(urls[0]) || DZ_RE.test(urls[0]))) {
    $('#url').value = ''; plOpen = true; plKey = '';
    try { render(await api('/api/plinfo', {url: urls[0]})); } catch(e){ toast(e.message, 'err'); }
    return;
  }
  try {
    render(await api('/api/add', {urls}));
    $('#url').value = '';
    toast(urls.length > 1 ? `${urls.length} liens ajoutés` : 'Ajouté à la file');
  } catch(e){ toast(e.message, 'err'); }
}
$('#form').onsubmit = e => { e.preventDefault(); add($('#url').value); };

/* --- Recherche --- */
const GO_DL = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12"/><path d="m7 10 5 5 5-5"/><path d="M5 21h14"/></svg>Convertir';
const GO_SEARCH = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg>Rechercher';
function updateGo(){ const v = $('#url').value; $('#go').innerHTML = (!v.trim() || extract(v).length) ? GO_DL : GO_SEARCH; }
$('#url').addEventListener('input', updateGo); updateGo();
const added = new Set();
let searchKey = '';
let dzPick = null;
async function search(q){
  if (!q) dzPick = null;
  try { render(await api('/api/search', {q})); } catch(e){ toast(e.message, 'err'); }
}
$('#sclose').innerHTML = I.x;
$('#sclose').onclick = () => { search(''); };
const SRC = { ytmusic: 'YouTube Music', youtube: 'YouTube', soundcloud: 'SoundCloud' };
let srcTab = 'all';
$('#sres').addEventListener('click', async e => {
  const t = e.target.closest('[data-tab-src]');
  if (t) { srcTab = t.dataset.tabSrc; searchKey = ''; renderSearch(state.search); return; }
  if (e.target.closest('#smore')) { try { render(await api('/api/search', {q: state.search.q, more: true})); } catch(err){ toast(err.message, 'err'); } return; }
  const b = e.target.closest('[data-add]'); if (!b || b.classList.contains('done')) return;
  const u = b.dataset.add;
  if (dzPick) {   // version choisie à la main pour un titre Deezer introuvable : garde le nom, l'album et la pochette Deezer
    try { render(await api('/api/dzpick', {id: dzPick, url: u})); added.add(u); searchKey = ''; dzPick = null; search(''); toast('Version choisie : téléchargement lancé', 'ok'); }
    catch(err){ toast(err.message, 'err'); }
    return;
  }
  try { render(await api('/api/add', {urls:[u]})); added.add(u); searchKey = ''; render(state); toast('Ajouté à la file'); }
  catch(err){ toast(err.message, 'err'); }
});
function renderSearch(sr){
  const key = JSON.stringify(sr) + [...added].join();
  if (key === searchKey) return;
  searchKey = key;
  const on = sr && sr.status !== 'vide';
  $('#ssec').hidden = !on;
  if (!on) return;
  $('#stitle').textContent = `Résultats pour « ${sr.q} »`;
  const box = $('#sres'); box.classList.add('res');
  const res = sr.results || [], st = sr.sources || {};
  const srcs = Object.keys(SRC).filter(k => st[k]);
  if (srcTab !== 'all' && !srcs.includes(srcTab)) srcTab = 'all';
  const count = k => res.filter(r => r.src === k).length;
  const uniq = res.filter(r => !r.dup);
  const spin = k => st[k] === 'recherche' ? '<span class="mini-spin"></span>' : '';
  const tabs = srcs.length > 1 ? `<div class="stabs">
      <button data-tab-src="all" class="${srcTab === 'all' ? 'on' : ''}">Tout <small>${uniq.length}</small></button>
      ${srcs.map(k => `<button data-tab-src="${k}" class="${srcTab === k ? 'on' : ''}"><i class="dot-${k}"></i>${SRC[k]} ${st[k] === 'recherche' ? spin(k) : `<small>${st[k] === 'erreur' ? '!' : count(k)}</small>`}</button>`).join('')}
    </div>` : '';
  const shown = srcTab === 'all' ? uniq : res.filter(r => r.src === srcTab);
  const skel = Array.from({length: 3}, () => `<div class="item"><div class="thumb"></div><div class="meta"><div class="sk" style="width:60%"></div><div class="sk" style="width:30%;margin-top:10px"></div></div></div>`).join('');
  let body;
  if (shown.length) {
    body = shown.map(r => `<div class="item">${thumb(r.src === 'soundcloud' ? '' : r.id, r.duration, false, r.thumb)}
      <div class="meta"><div class="t" title="${esc(r.title)}">${esc(r.title)}</div><div class="s"><span class="badge b-${r.src}">${SRC[r.src]}</span>${esc(r.channel)}</div></div>
      <button class="add ${added.has(r.url) ? 'done' : ''}" data-add="${esc(r.url)}">${added.has(r.url) ? '✓ Ajouté' : GO_DL}</button></div>`).join('');
    if (sr.status === 'recherche' && srcTab === 'all') body += skel;
  } else if (sr.status === 'recherche' || st[srcTab] === 'recherche') body = skel;
  else body = `<div class="empty">${st[srcTab] === 'erreur' || sr.status === 'erreur' ? 'La recherche a échoué sur cette source, réessaie dans un instant' : 'Aucun résultat'}</div>`;
  const more = sr.status !== 'recherche' && res.length && sr.count < 40
    ? `<button class="btn-ghost more" id="smore">Plus de résultats</button>` : '';
  box.innerHTML = tabs + body + more;
}
$('#paste').onclick = async () => {
  try { const t = await navigator.clipboard.readText(); if (extract(t).length) add(t); else { $('#url').value = t; $('#url').focus(); } }
  catch { $('#url').focus(); toast('Utilise Ctrl + V'); }
};
document.addEventListener('paste', e => {
  if (e.target.matches('input')) return;
  const t = e.clipboardData.getData('text'); if (extract(t).length){ e.preventDefault(); add(t); }
});
const hero = $('#hero');
['dragenter','dragover'].forEach(ev => document.addEventListener(ev, e => { e.preventDefault(); hero.classList.add('drag'); }));
['dragleave','drop'].forEach(ev => document.addEventListener(ev, e => { if (ev === 'dragleave' && e.relatedTarget) return; hero.classList.remove('drag'); }));
document.addEventListener('drop', e => { e.preventDefault(); add(e.dataTransfer.getData('text/uri-list') || e.dataTransfer.getData('text')); });

/* --- Journal des versions : ajouter une entrée en tête à chaque évolution --- */
const CHANGELOG = [
  ['4.7', '13/12/2026', ['Smart Mix : à chaque changement de morceau, l’Auto-DJ choisit tout seul le bon enchaînement selon le tempo, la tonalité et l’énergie des deux titres : fondu long calé (tonalités compatibles), fondu court calé avec filtre (tonalités éloignées), montée rapide (l’énergie grimpe) ou écho de sortie (tempos trop différents pour être calés)', 'Le départ de l’enchaînement se fait sur une phrase musicale, juste avant la vraie fin du morceau (le silence et la fin du fondu ne sont plus joués)', 'Le copilote annonce ce que Smart Mix va faire, et le bouton « Smart Mix » (à côté de « Enchaîner ») permet de revenir aux réglages manuels 4/8/16 s et Calé', 'Télécommande sur téléphone : si le pare-feu de Windows bloque la connexion (page blanche puis « le serveur ne répondait plus »), la fenêtre Téléphone le signale et un bouton l’autorise en un clic, uniquement pour les appareils du réseau de la maison']],
  ['4.6', '13/12/2026', ['Préparation de la soirée : avant de démarrer l’Auto-DJ (ou un dossier), les morceaux pas encore analysés le sont d’abord, avec une barre de progression et un bouton « Lancer sans attendre »', 'Formes d’onde gardées sur le PC : un morceau déjà analysé arrive sur la platine instantanément, sans relire le fichier, même pendant que l’autre joue', 'La copie pour le scratch se prépare seulement quand rien ne joue ou quand tu touches le disque : plus aucun travail lourd pendant la lecture']],
  ['4.5.2', '13/12/2026', ['Mix plus fluide sur les PC modestes : chaque morceau chargé n’est plus téléchargé et décodé qu’une fois (au lieu de deux), et les calculs (forme d’onde, tempo, tonalité) se font en arrière-plan sans bloquer la fenêtre', 'Correction : l’analyse de fond de la bibliothèque se met en pause pendant que les platines jouent et pendant l’Auto-DJ (elle continuait avant, et faisait ramer la lecture)']],
  ['4.5.1', '13/12/2026', ['Correction : les morceaux trouvés dans un dossier gardent l’ordre des fichiers (01, 02, 03…) au lieu d’arriver à l’envers', 'Liste de soirée : bouton « Trier » avec 4 choix : dans l’ordre des fichiers (01, 02, 03…), aléatoire, alphabétique ou par tempo', 'Les questions de confirmation (supprimer, vider une liste, dossier pour l’Auto-DJ…) s’affichent dans une fenêtre aux couleurs de l’appli au lieu de la fenêtre blanche du navigateur ; pour un dossier : « Remplacer la liste », « Ajouter à la suite » ou « Annuler »', '« Dossier MP3 », « Afficher dans le dossier » et les autres boutons qui ouvrent l’explorateur : la fenêtre s’ouvre maintenant au premier plan, devant YT MP3']],
  ['4.5', '13/12/2026', ['Auto-DJ sur un dossier : bouton « Dossier… » à côté de l’Auto-DJ, tu choisis un dossier de ton PC (playlist, soirée…), ses morceaux forment la liste de soirée dans l’ordre des fichiers et l’Auto-DJ démarre', 'Les morceaux d’un dossier choisi ainsi se retirent de la bibliothèque sans jamais supprimer tes fichiers']],
  ['4.4', '13/12/2026', ['Bibliothèque : les morceaux que tu poses toi-même dans le dossier MP3 (et ses sous-dossiers) apparaissent tout seuls, avec leur titre, leur artiste et leur pochette, prêts pour le Mix et l’Auto-DJ', 'Le dossier est revérifié au démarrage, quand tu reviens sur la fenêtre et toutes les 90 secondes ; un fichier supprimé du dossier disparaît aussi de la liste', 'Mix : bouton « Tout ajouter à la liste » pour mettre toute la bibliothèque (ou ta recherche) dans la liste de soirée d’un coup', 'Bouton Auto-DJ : nouvelle icône « lecture en boucle » (l’ancienne ressemblait à un chargement bloqué), animée seulement quand l’Auto-DJ tourne']],
  ['4.3.1', '02/12/2026', ['Nouveau logo (lecture + téléchargement + étincelle IA), affiché dans la barre des tâches, la barre de titre, le raccourci du bureau et sur la télécommande du téléphone']],
  ['4.3', '02/12/2026', ['Playlists et albums Deezer : colle le lien, chaque titre est retrouvé sur YouTube (version album en priorité) et enregistré avec le nom, l’album et la pochette de Deezer', 'Suivi des playlists Deezer : les titres que tu y ajoutes se téléchargent tout seuls', 'Titre Deezer introuvable : la loupe te laisse choisir toi-même la bonne version', 'Paramètres > Mises à jour : bouton « Revenir à la version précédente »']],
  ['4.2.1', '24/11/2026', ['Correction : YT MP3 ne s’arrête plus quand sa fenêtre reste longtemps ouverte en arrière-plan (Edge la met en veille) ; il ne s’arrête que si la fenêtre est vraiment fermée']],
  ['4.2', '22/11/2026', ['Prochain titre idéal : le copilote du Mix propose 3 morceaux selon le tempo, la tonalité et l’énergie, en évitant le même artiste deux fois de suite', 'Énergie de chaque morceau estimée sur 10 (⚡ dans la bibliothèque du Mix), avec un choix Calmer / Garder / Monter pour la suite', 'Tracklist de soirée : chaque morceau passé dans la salle est noté avec l’heure, à copier (YouTube, Mixcloud) ou enregistrer en .txt, calée si besoin sur ton enregistrement du mix']],
  ['4.1', '22/11/2026', ['Limiteur de sortie sur le Mix : le son ne sature plus quand tu empiles sirènes et gunshots sur le morceau (bouton « Limiteur », il s’allume quand il travaille)', 'Voix / Instru en direct sur chaque platine : pour les morceaux séparés, la bascule est instantanée, sans coupure ni décalage', 'Dubplates parlées : tape « Big up… pull up selecta ! », une voix Windows le dit avec les effets sound system, prêt pour un pad', 'Nouvelle page de pads BOUCLES : repère + boucle en un clic, sauts de 4 ou 16 temps calés sur le rythme, boucle ½ et ×2', 'Barre latérale : la durée totale de la bibliothèque s’affiche à côté du nombre de titres']],
  ['4.0.2', '22/11/2026', ['Barre latérale : la durée totale de la bibliothèque s’affiche à côté du nombre de titres']],
  ['4.0.1', '18/11/2026', ['Correction : les sons du sampler passent maintenant par leur platine (volume, crossfader, casque, effets) : un pad de la platine B ne sort plus en salle quand le crossfader est sur A', 'Sur le téléphone, le sampler joue sur la platine choisie en haut de l’onglet Pads']],
  ['4.0', '14/11/2026', ['Nouvelle interface : barre latérale, panneaux translucides, nouvelle typographie, sur tous les écrans', 'Copilote : écris ce que tu veux dans la barre (« entre 95 et 105 BPM », « compatible avec … », « charge … sur B », « mixtape de 30 min », « sépare la voix de … »)', 'Barre de commande Ctrl + K depuis n’importe quel écran', 'Suggestions sur l’accueil : doublons, titres prêts à mixer, morceaux à séparer', 'Dans le Mix : le copilote propose le morceau suivant et le bon type d’enchaînement', 'L’analyse du tempo et de la tonalité se fait maintenant sur tous les écrans']],
  ['3.5', '03/11/2026', ['Scratch sur la molette : pose la main sur le disque, il s’arrête ; pousse et tire, le son suit ton geste en avant comme en arrière ; lâche, la platine repart']],
  ['3.4', '03/11/2026', ['Sampler resserré : seuls les sons gardés sur les pads restent, sans emplacement vide, en banques de 8 pads (le bouton 🎤 MA VOIX passe à côté de + IMPORTER)', 'Bruitages intégrés réduits à Laser et Rewind ; les effets automatiques de la Mixtape utilisent tes sons du pack Dancehall']],
  ['3.3', '03/11/2026', ['Sampler à ta main : clic droit sur un pad pour l’écouter, changer de sample ou libérer l’emplacement ; clic droit (ou clic) sur un pad vide pour y ajouter n’importe quel son', '« + BANQUE » ajoute une page de pads vides ; ta disposition est gardée et suivie par la télécommande']],
  ['3.2', '03/11/2026', ['Import d’un pack de sons en un clic (fichier ZIP téléchargé, sons ou dossier) : extraction, volume harmonisé, rangement dans un dossier au nom du pack', 'Les sons perso peuvent être rangés en sous-dossiers (un par pack)']],
  ['3.1', '03/11/2026', ['9 nouveaux bruitages sound system : gamelles, gamelles de la foule, sifflet, gunshot, corne de brume, rewind, tonnerre, boom, cloche', 'Cris d’ambiance (« Pull up selecta! », « Wheel up! », « Rewind! », « Big up massive! »…) créés avec la voix de Windows et traités façon sound system', 'Enregistre ta propre voix au micro avec 4 effets (sound system, mégaphone, grosse voix, naturel) : elle rejoint le sampler et la Mixtape', 'Sampler en banques de pads (PC et téléphone)']],
  ['3.0', '30/10/2026', ['Nouvel onglet Mix façon logiciel DJ : formes d’onde zoomées qui défilent, molettes, table de mix centrale avec boutons rotatifs, faders et vumètres', 'Pads en caoutchouc sur chaque platine : repères, boucles, effets à maintenir (écho, réverb, filtres, gate, roll, sans basses, frein) et sampler (sirènes, corne… et tes sons perso)', 'Télécommande sur téléphone : scanne un QR code et pilote platines, crossfader, Auto-DJ, pads et chargement des morceaux depuis le canapé']],
  ['2.9.1', '30/10/2026', ['Correction : YT MP3 ne se bloque plus pendant le choix d\'un dossier (la musique continue de jouer)', 'Correction : « Relancer YT MP3 » remplace un moteur bloqué au lieu de démarrer à côté sans être retrouvé', 'La lecture d\'un très gros dossier pour une mixtape est limitée pour rester rapide', 'Journal du moteur (fichier moteur.log) pour diagnostiquer un éventuel plantage']],
  ['2.9', '26/10/2026', ['Onglet Mix : deux vraies platines vinyle qui tournent avec la musique, la pochette du morceau au centre du disque', 'Bras de lecture qui se pose et avance sur le disque, fader de pitch, bouton START et petit écran rétro (BPM, temps restant, tonalité)', 'Fais tourner le disque à la main pour te déplacer dans le morceau']],
  ['2.8', '22/10/2026', ['Nouvel onglet Mixtape : choisis un dossier (un ou plusieurs artistes) ou des titres de ta bibliothèque, YT MP3 crée un seul MP3 enchaîné', 'Morceaux rangés par tempo (ou tempo + tonalité), enchaînements calés sur le rythme avec accélération / ralentissement progressif', 'Style sound system : rewind (wheel up), sortie en écho, coupure, avec sirènes, corne, laser, bombe et tes propres sons', 'Pré-écoute de chaque enchaînement, chapitres et liste des morceaux dans la mixtape finale']],
  ['2.7.1', '14/10/2026', ['Mix : protection contre les coupures, si tu charges un morceau sur la platine qui joue, YT MP3 te propose de le mettre sur l\'autre platine']],
  ['2.7', '14/10/2026', ['Enchaînement calé sur le rythme : le morceau suivant prend le tempo du morceau en cours et démarre pile sur le premier temps d\'une mesure', 'Durée de l\'enchaînement arrondie à des mesures entières, échange des basses à mi-parcours (pas de grosses caisses qui se chevauchent)', 'Bouton « Calé » pour revenir au fondu simple si tu préfères']],
  ['2.6', '14/10/2026', ['Séparation voix / instrumental 10 à 20 fois plus rapide avec une carte graphique NVIDIA (activation en un clic dans Paramètres)', 'Sans carte NVIDIA : séparation environ 15 % plus rapide sur le processeur', 'Durée de chaque séparation affichée à la fin']],
  ['2.5', '14/10/2026', ['Mix : liste de soirée (glisser-déposer, tri par BPM) et Auto-DJ qui enchaîne tout seul, calé sur le tempo', 'Tonalité de chaque morceau (notation Camelot) et suggestions de morceaux compatibles', 'Effets Écho et Réverb sur chaque platine', 'Playlists YouTube : téléchargement de toute la playlist en un clic, et suivi automatique des nouveaux titres', 'Mixtapes : bouton pour les découper en morceaux séparés (l\'original reste intact)', 'Copie sur clé USB : sélection, liste de soirée, fichiers numérotés, noms sans accents', 'Choix de la sortie audio du lecteur (enceinte Bluetooth comme un Echo Dot, par exemple)']],
  ['2.4', '14/10/2026', ['Mix : pré-écoute au casque (sortie salle et sortie casque séparées)', 'SYNC aligne maintenant les temps et les garde calés, indicateur des 4 temps de la mesure', '4 hot cues par morceau (mémorisés), boucles de 4 et 8 temps, filtre passe-bas / passe-haut', 'Enregistrement du mix en MP3 directement dans ta bibliothèque', 'Raccourcis clavier (A/Z/E et P/O/I, 1-4 et 7-0, Espace, flèches)']],
  ['2.3.1', '13/10/2026', ['Les nouvelles versions sont détectées dès leur dépôt sur GitHub (plus d\'attente de 5 minutes)']],
  ['2.3', '13/10/2026', ['Nouvel onglet Mix : deux platines A et B comme un logiciel DJ', 'BPM détecté automatiquement, tempo ±8 % sans changer la tonalité, bouton SYNC', 'Égaliseur 3 bandes avec coupure, volume par platine, crossfader et enchaînement automatique (4, 8 ou 16 s)', 'Voix / Instrumental au choix sur chaque platine pour mélanger deux morceaux']],
  ['2.2', '13/10/2026', ['Nouvelle version détectée même quand l\'application est déjà ouverte (vérification toutes les 30 min)', 'Fenêtre de proposition avec la liste des nouveautés : Installer maintenant / Plus tard', 'Si un téléchargement est en cours, la mise à jour attend qu\'il soit terminé puis s\'installe toute seule']],
  ['2.1', '13/10/2026', ['Mises à jour intégrées depuis GitHub : vérification au démarrage, installation en un clic, sans alerte Windows', 'Installation en une ligne de commande, sans .exe à télécharger']],
  ['2.0.2', '13/10/2026', ['Noms propres : tirets spéciaux reconnus, « CLIP OFFICIEL » retiré même sans parenthèses', 'Titres du type « Artiste 1 - Artiste 2 " Titre " » correctement séparés']],
  ['2.0.1', '13/10/2026', ['Correction : le moteur ne s\'arrête plus après une mise en veille du PC (erreur « Failed to fetch »)', 'Si le moteur s\'arrête quand même, un bouton « Relancer YT MP3 » apparaît et la fenêtre se reconnecte toute seule']],
  ['2.0', '11/10/2026', ['Recherche multi-sources en parallèle : YouTube Music, YouTube et SoundCloud', 'Onglets par source, badges, doublons fusionnés (version YouTube Music privilégiée)', 'Bouton « Plus de résultats » (jusqu\'à 40 par source)', 'Choix des sources dans Paramètres, pochettes SoundCloud prises en charge']],
  ['1.9', '11/10/2026', ['Lecteur intégré : file de lecture, aléatoire, répétition, volume', 'Fondu enchaîné de 6 s entre les morceaux (mode soirée)', 'Bascule Original / Voix / Instrumental en pleine lecture', 'Touches multimédia du clavier, Espace, flèches, N / P']],
  ['1.8.3', '11/10/2026', ['Correction de l\'installation du module de séparation (Demucs 4.1.0, sans compilation)', 'En cas d\'échec, la cause exacte s\'affiche dans la carte']],
  ['1.8.2', '11/10/2026', ['Plus de lanceur .exe maison : les raccourcis démarrent directement PowerShell (fini les alertes antivirus au lancement)']],
  ['1.8.1', '11/10/2026', ['Démarrage fiable même si le port 8765 est déjà occupé (ancienne version encore ouverte, autre logiciel)']],
  ['1.8', '11/10/2026', ['Plus besoin de droits administrateur : nouveau serveur interne', 'Vrai logiciel à installer (installateur .exe, menu Démarrer, bureau, désinstallation)', 'Version installée : MP3 rangés par défaut dans Musique\\YT MP3']],
  ['1.7', '11/10/2026', ['Séparation voix / instrumental (module optionnel Demucs) : deux MP3 en sortie, avec tags et pochette']],
  ['1.6', '11/10/2026', ['Recherche directe : tape « artiste titre » sans passer par YouTube', 'Ne garder que la musique : intros parlées, scènes de clip et silences retirés', 'Noms et tags propres (artiste / titre séparés, « Clip Officiel », « HD »… retirés) et pochette carrée']],
  ['1.5', '11/10/2026', ['Numéro de version affiché et journal des évolutions']],
  ['1.4', '11/10/2026', ['Volume homogène : tous les morceaux au même niveau sonore (-14 LUFS)']],
  ['1.3', '11/10/2026', ['Analyse de la piste audio source', 'Débit MP3 choisi automatiquement, sans gonfler les fichiers pour rien']],
  ['1.2', '11/10/2026', ['Retélécharger un titre remplace l\'ancien fichier au lieu de créer un doublon']],
  ['1.1', '11/10/2026', ['Onglet Paramètres : dossier de téléchargement, session Firefox', 'Nouvelles tentatives automatiques en cas d\'erreur 403', 'yt-dlp en version nightly']],
  ['1.0', '11/10/2026', ['Application fenêtrée : file d\'attente, bibliothèque, miniatures, glisser-déposer']]
];
let changelogShown = false;
function renderAbout(v){
  $('#appver').textContent = 'v' + v;
  if (changelogShown) return;
  changelogShown = true;
  $('#aboutTxt').textContent = `Tu utilises YT MP3 v${v}.`;
  $('#log').innerHTML = CHANGELOG.map(([ver, date, items]) =>
    `<li class="${ver === v ? 'cur' : ''}"><div class="v">v${ver}<small>${date}</small></div><ul>${items.map(i => `<li>${esc(i)}</li>`).join('')}</ul></li>`).join('');
  // Annonce une fois après chaque mise à jour
  let last = null; try { last = localStorage.getItem('appver'); } catch {}
  if (last && last !== v) {
    const news = (CHANGELOG.find(c => c[0] === v) || [,,[]])[2];
    toast(`Mise à jour v${v} : ${news.join(' · ')}`, 'ok');
  }
  try { localStorage.setItem('appver', v); } catch {}
}
$('#appver').onclick = () => { show('set'); setTimeout(() => $('#about').scrollIntoView({behavior:'smooth'}), 50); };

/* --- Séparation : carte des paramètres --- */
let sepKey = '';
function gpuHtml(sp){
  const n = esc(sp.gpuName || 'NVIDIA');
  if (sp.gpu === 'pret') return `<div class="gpubox on"><b>⚡ Accélération par la carte graphique active</b><span>${n} : compte environ 10 à 30 secondes par morceau.</span></div>`;
  if (sp.gpu === 'installation') return `<div class="gpubox"><div class="sepst"><div class="spin"></div><span>Téléchargement de PyTorch pour ta carte ${n} (environ 2,5 Go)…<br><small style="color:var(--muted)">Les séparations reprendront ensuite, beaucoup plus vite.</small></span></div></div>`;
  if (sp.gpu === 'dispo' || sp.gpu === 'erreur') return `<div class="gpubox"><b>Carte graphique détectée : ${n}</b><span>Elle peut séparer les morceaux 10 à 20 fois plus vite que le processeur (environ 10 à 30 secondes au lieu de 1 à 3 minutes). Téléchargement unique d'environ 2,5 Go.</span>
      ${sp.gpu === 'erreur' ? `<p class="st err" style="white-space:normal;margin:10px 0 0">${esc(sp.gpuError)}</p>` : ''}
      <button class="go sm" data-act="gpuinstall" style="margin-top:12px;align-self:flex-start">⚡ ${sp.gpu === 'erreur' ? 'Réessayer' : 'Activer l\'accélération'}</button></div>`;
  return `<div class="gpubox"><b>Séparation sur le processeur</b><span>Aucune carte graphique NVIDIA détectée : les cartes AMD et Intel ne sont pas prises en charge par le moteur de séparation. Astuce : ferme les autres logiciels lourds pendant une séparation.</span></div>`;
}
function renderSepCard(sp){
  const key = JSON.stringify(sp); if (key === sepKey) return; sepKey = key;
  const box = $('#sepbox');
  if (sp.state === 'pret') box.innerHTML = `<div class="sepst ok-txt">✓ Module installé. Utilise le bouton ${I.split} sur un titre de la bibliothèque.</div>` + gpuHtml(sp);
  else if (sp.state === 'installation') box.innerHTML = `<div class="sepst"><div class="spin"></div><span>${esc(sp.step || 'Installation…')}<br><small style="color:var(--muted)">Tu peux continuer à utiliser l'application pendant ce temps.</small></span></div>`;
  else if (sp.state === 'erreur') box.innerHTML = `<p class="st err" style="white-space:normal;margin-bottom:12px">${esc(sp.error)}</p><button class="go sm" data-act="sepinstall">${I.retry}Réessayer l'installation</button>`;
  else box.innerHTML = `<button class="go sm" data-act="sepinstall">Installer le module (≈ 1,2 Go)</button>`;
}

/* ===================== Lecteur intégré ===================== */
const FADE = 6;   // durée du fondu enchaîné (secondes)
const P = { queue: [], idx: -1, id: null, stem: 'orig', playing: false, fading: false,
            shuffle: false, repeat: 'off', fade: false, vol: 0.8, muted: false };
try { Object.assign(P, JSON.parse(localStorage.getItem('player') || '{}'), { queue: [], idx: -1, id: null, playing: false, fading: false }); } catch {}
const decks = [new Audio(), new Audio()];
let deck = 0;                       // lecteur actif (l'autre sert au fondu)
const A = () => decks[deck];
decks.forEach(a => { a.preload = 'auto'; });
function savePlayer(){ try { localStorage.setItem('player', JSON.stringify({shuffle:P.shuffle, repeat:P.repeat, fade:P.fade, vol:P.vol, muted:P.muted})); } catch {} }
const byId = id => (state && state.history || []).find(x => x.id === id);
const fmtT = t => !isFinite(t) || t < 0 ? '0:00' : `${Math.floor(t / 60)}:${String(Math.floor(t % 60)).padStart(2, '0')}`;
const outVol = () => P.muted ? 0 : P.vol;
const url = (id, stem) => `/media/${id}/${stem}.mp3`;

function stemFor(x, want){ return (want === 'voix' && x.voix) || (want === 'instru' && x.instru) ? want : 'orig'; }

// Démarre la lecture d'un titre et prend la liste visible comme file de lecture
function playFrom(id, stem){
  const visible = [...document.querySelectorAll('#lib .item[data-id]')].map(e => e.dataset.id);
  P.queue = visible.length ? visible : (state.history || []).filter(x => x.exists).map(x => x.id);
  P.idx = Math.max(0, P.queue.indexOf(id));
  P.stem = stem || 'orig';
  load(id);
}

function load(id, opts = {}){
  const x = byId(id); if (!x) return;
  const st = stemFor(x, P.stem);
  const a = opts.deck !== undefined ? decks[opts.deck] : A();
  a.src = url(id, st);
  a.volume = opts.silent ? 0 : outVol();
  if (opts.at) a.addEventListener('loadedmetadata', () => { a.currentTime = opts.at; }, { once: true });
  a.play().catch(() => {});
  if (!opts.silent) { P.id = id; updateMeta(); }
}

function nextIndex(dir = 1){
  const n = P.queue.length; if (!n) return -1;
  if (P.shuffle && dir > 0 && n > 1) { let i; do { i = Math.floor(Math.random() * n); } while (i === P.idx); return i; }
  const i = P.idx + dir;
  if (i >= n) return P.repeat === 'all' ? 0 : -1;
  if (i < 0) return P.repeat === 'all' ? n - 1 : 0;
  return i;
}
function go(dir){
  cancelFade();
  if (dir < 0 && A().currentTime > 3) { A().currentTime = 0; return; }
  const i = nextIndex(dir);
  if (i < 0) { A().pause(); A().currentTime = 0; return; }
  P.idx = i; load(P.queue[i]);
}

// ---- Fondu enchaîné : le morceau suivant démarre sur le 2e lecteur pendant que le premier s'éteint ----
let fadeTimer = null;
function cancelFade(){
  if (!fadeTimer) return;
  clearInterval(fadeTimer); fadeTimer = null; P.fading = false;
  const other = decks[1 - deck]; other.pause(); other.removeAttribute('src');
  A().volume = outVol();
}
function startFade(){
  const i = nextIndex(1); if (i < 0) return;
  P.fading = true;
  const from = A(), toDeck = 1 - deck, to = decks[toDeck];
  load(P.queue[i], { deck: toDeck, silent: true });
  const t0 = performance.now();
  fadeTimer = setInterval(() => {
    const k = Math.min(1, (performance.now() - t0) / (FADE * 1000));
    from.volume = outVol() * (1 - k); to.volume = outVol() * k;
    if (k >= 1) {
      clearInterval(fadeTimer); fadeTimer = null;
      from.pause(); from.removeAttribute('src');
      deck = toDeck; P.idx = i; P.id = P.queue[i]; P.fading = false; updateMeta();
    }
  }, 50);
}

decks.forEach((a, n) => {
  a.addEventListener('timeupdate', () => {
    if (n !== deck) return;
    updateTime();
    if (P.fade && !P.fading && P.repeat !== 'one' && a.duration > FADE * 3 && a.duration - a.currentTime <= FADE) startFade();
  });
  a.addEventListener('ended', () => {
    if (n !== deck || P.fading) return;
    if (P.repeat === 'one') { a.currentTime = 0; a.play(); return; }
    go(1);
  });
  a.addEventListener('play', () => { if (n === deck) { djPauseAll(); P.playing = true; updateMeta(); } });
  a.addEventListener('pause', () => { if (n === deck && !P.fading) { P.playing = false; updateMeta(); } });
  a.addEventListener('error', () => { if (n === deck && a.getAttribute('src')) { toast('Lecture impossible de ce fichier', 'err'); setTimeout(() => go(1), 800); } });
});

function togglePlay(){ if (!P.id) { const f = document.querySelector('#lib .item[data-id]'); if (f) playFrom(f.dataset.id); return; } A().paused ? A().play() : A().pause(); }

// ---- Affichage ----
function setRange(el, k){ el.style.setProperty('--p', (k * 100).toFixed(2) + '%'); }
let seeking = false;
function updateTime(){
  const a = A();
  $('#plCur').textContent = fmtT(a.currentTime); $('#plDur').textContent = fmtT(a.duration);
  if (!seeking && a.duration) { const k = a.currentTime / a.duration; $('#plSeek').value = k * 1000; setRange($('#plSeek'), k); }
}
function updateMeta(){
  const x = byId(P.id);
  document.body.classList.toggle('has-player', !!x);
  $('#player').hidden = !x;
  if (!x) return;
  const st = stemFor(x, P.stem);
  $('#plTitle').textContent = x.title;
  $('#plSub').textContent = x.uploader + (st !== 'orig' ? (st === 'voix' ? ' · Voix seules' : ' · Instrumental') : '');
  const cv = coverUrl(x.vid, x.thumb);
  $('#plCover').style.backgroundImage = cv ? `url('${cv.replace(/'/g, '%27')}')` : '';
  $('#plCover').innerHTML = cv ? '' : I.note;
  $('#plPlay').innerHTML = P.playing ? I.pause : I.play;
  $('#plShuffle').classList.toggle('on', P.shuffle);
  $('#plRepeat').classList.toggle('on', P.repeat !== 'off');
  $('#plRepeat').innerHTML = I.repeat + (P.repeat === 'one' ? '<small>1</small>' : '');
  $('#plRepeat').title = {off:'Répéter : désactivé', all:'Répéter : toute la liste', one:'Répéter : ce titre'}[P.repeat];
  $('#plFade').classList.toggle('on', P.fade);
  $('#plFade').innerHTML = I.fade + 'Fondu';
  $('#plMute').innerHTML = P.muted || P.vol === 0 ? I.mute : I.vol;
  $('#plVol').value = Math.round(P.vol * 100); setRange($('#plVol'), P.vol);
  document.querySelectorAll('#plStem button').forEach(b => {
    b.disabled = b.dataset.s !== 'orig' && !x[b.dataset.s];
    b.classList.toggle('on', b.dataset.s === st);
  });
  $('#plStem').style.display = (x.voix || x.instru) ? '' : 'none';
  document.title = (P.playing ? '▶ ' : '') + x.title + ' — YT MP3';
  if ('mediaSession' in navigator) {
    navigator.mediaSession.metadata = new MediaMetadata({ title: x.title, artist: x.uploader, album: 'YT MP3',
      artwork: coverUrl(x.vid, x.thumb, true) ? [{ src: coverUrl(x.vid, x.thumb, true) }] : [] });
    navigator.mediaSession.playbackState = P.playing ? 'playing' : 'paused';
  }
  libKey = ''; if (state) render(state);   // met à jour l'indicateur dans la bibliothèque
}

// ---- Commandes ----
$('#plShuffle').innerHTML = I.shuffle; $('#plPrev').innerHTML = I.prev; $('#plNext').innerHTML = I.next;
$('#plPlay').onclick = togglePlay;
$('#plPrev').onclick = () => go(-1);
$('#plNext').onclick = () => go(1);
$('#plShuffle').onclick = () => { P.shuffle = !P.shuffle; savePlayer(); updateMeta(); };
$('#plRepeat').onclick = () => { P.repeat = {off:'all', all:'one', one:'off'}[P.repeat]; savePlayer(); updateMeta(); };
$('#plFade').onclick = () => { P.fade = !P.fade; if (!P.fade) cancelFade(); savePlayer(); updateMeta(); toast(P.fade ? 'Fondu enchaîné activé' : 'Fondu enchaîné désactivé'); };
$('#plMute').onclick = () => { P.muted = !P.muted; A().volume = outVol(); savePlayer(); updateMeta(); };
$('#plVol').oninput = e => { P.vol = e.target.value / 100; P.muted = false; if (!P.fading) A().volume = outVol(); setRange(e.target, P.vol); savePlayer(); $('#plMute').innerHTML = P.vol === 0 ? I.mute : I.vol; };
$('#plSeek').oninput = e => { seeking = true; setRange(e.target, e.target.value / 1000); $('#plCur').textContent = fmtT(e.target.value / 1000 * A().duration); };
$('#plSeek').onchange = e => { cancelFade(); if (A().duration) A().currentTime = e.target.value / 1000 * A().duration; seeking = false; };
$('#plStem').onclick = e => {
  const b = e.target.closest('button'); if (!b || b.disabled) return;
  P.stem = b.dataset.s; cancelFade();
  const t = A().currentTime, wasPlaying = !A().paused;
  load(P.id, { at: t }); if (!wasPlaying) A().pause();
};
document.addEventListener('keydown', e => {
  if (!$('#v-dj').hidden) return;   // l'onglet Mix a ses propres raccourcis
  if (e.target.matches('input:not([type=range]), textarea') || !P.id) return;
  if (e.code === 'Space') { e.preventDefault(); togglePlay(); }
  else if (e.code === 'ArrowRight') { A().currentTime = Math.min(A().duration || 0, A().currentTime + 5); }
  else if (e.code === 'ArrowLeft') { A().currentTime = Math.max(0, A().currentTime - 5); }
  else if (e.code === 'KeyN') go(1);
  else if (e.code === 'KeyP') go(-1);
});
if ('mediaSession' in navigator) {
  const ms = navigator.mediaSession;
  ms.setActionHandler('play', () => A().play());
  ms.setActionHandler('pause', () => A().pause());
  ms.setActionHandler('previoustrack', () => go(-1));
  ms.setActionHandler('nexttrack', () => go(1));
  try { ms.setActionHandler('seekto', d => { A().currentTime = d.seekTime; }); } catch {}
}

/* --- Mises à jour --- */
let bootVersion = null, updating = false, updKey = '';
function renderUpdate(s){
  // Après une mise à jour, le moteur redémarre en nouvelle version : on recharge la page pour la nouvelle interface
  if (!bootVersion) bootVersion = s.appVersion;
  else if (s.appVersion !== bootVersion) { location.reload(); return; }
  const u = s.update || {};
  const nv = $('#newver');
  nv.hidden = u.state !== 'dispo';
  nv.textContent = u.planned ? `Mise à jour v${u.latest} prévue` : `Mise à jour v${u.latest}`;
  const key = JSON.stringify(u); if (key === updKey) return; updKey = key;
  let html;
  if (u.state === 'verif') html = `<div class="updst"><div class="spin"></div>Recherche d'une mise à jour…</div>`;
  else if (u.state === 'dispo' && u.planned) html = `<div class="updst"><div class="spin"></div>La v${esc(u.latest)} s'installera automatiquement à la fin des téléchargements en cours.</div><button class="btn-ghost" id="cancelPlan">Annuler</button>`;
  else if (u.state === 'dispo') html = `<div class="updst">Nouvelle version disponible : <b>v${esc(u.latest)}</b> (tu as v${esc(s.appVersion)})</div>`
      + ((u.notes || []).length ? `<ul class="dlg-notes" style="margin:0 0 14px">${u.notes.map(n => `<li>${esc(n)}</li>`).join('')}</ul>` : '')
      + (u.canApply ? `<button class="go sm" id="doUpdate">${u.busy ? 'Installer à la fin des téléchargements' : 'Installer la mise à jour'}</button>`
                    : `<p class="st err" style="white-space:normal">Installe YT MP3 avec la commande d'installation pour profiter des mises à jour automatiques.</p>`);
  else if (u.state === 'ajour') html = `<div class="updst ok-txt">✓ Tu as la dernière version (v${esc(s.appVersion)}).</div><button class="btn-ghost" data-act="checkupdate">Vérifier à nouveau</button>`;
  else if (u.state === 'erreur') html = `<p class="st err" style="white-space:normal;margin-bottom:12px">${esc(u.error)}</p><button class="btn-ghost" data-act="checkupdate">Réessayer</button>`;
  else html = `<button class="btn-ghost" data-act="checkupdate">Rechercher une mise à jour</button>`;
  if (u.prev && u.canApply && !u.planned) html += `<div class="rollb"><button class="lnk" id="rollback">Revenir à la version précédente (v${esc(u.prev)})</button></div>`;
  $('#updbox').innerHTML = html;
  const rb = $('#rollback'); if (rb) rb.onclick = async () => {
    if (!(await askYes(`Revenir à la v${u.prev} ?`, `YT MP3 redémarre dans l’ancienne version. Ta bibliothèque et tes réglages ne bougent pas, et tu pourras réinstaller la v${s.appVersion} plus tard depuis cet écran.`, `Revenir à la v${u.prev}`))) return;
    try { localStorage.setItem('updDismissed', s.appVersion); } catch {}   // l'ancienne version ne reproposera pas tout de suite celle-ci
    try { const r = await api('/api/rollback', {}); if (r.error) { toast(r.error, 'err'); return; } showUpdating(u.prev, true); } catch(e){ toast(e.message, 'err'); }
  };
  const b = $('#doUpdate'); if (b) b.onclick = () => startUpdate(u);
  const c = $('#cancelPlan'); if (c) c.onclick = async () => { try { render(await api('/api/cancelupdate', {})); toast('Mise à jour programmée annulée'); } catch {} };
}

// Lance la mise à jour : tout de suite, ou à la fin des téléchargements en cours
let updatePlanned = false;
function showUpdating(v, back){
  updating = true; hideDlg();
  $('#ov').classList.add('show');
  $('#ovbox').innerHTML = `<div class="spin"></div><h3>${back ? 'Retour à la' : 'Mise à jour vers'} v${esc(v)}</h3><p>YT MP3 redémarre, la fenêtre va se recharger toute seule…</p>`;
}
async function startUpdate(u){
  const btns = [$('#doUpdate'), $('#dlgGo')].filter(Boolean);
  btns.forEach(x => { x.disabled = true; });
  try {
    const r = await api('/api/update', { whenIdle: !!u.busy });
    if (r.error) { toast(r.error, 'err'); return; }
    if (r.planned) { updatePlanned = true; hideDlg(); toast('La mise à jour s\'installera à la fin des téléchargements', 'ok'); return; }
    showUpdating(u.latest);
  } catch(e){ toast(e.message, 'err'); }
  finally { btns.forEach(x => { x.disabled = false; }); }
}

/* --- Fenêtre « nouvelle version disponible » : proposée d'elle-même, une fois par version --- */
let dlgShownFor = null;
function hideDlg(){ $('#upddlg').classList.remove('show'); }
function maybeOfferUpdate(s){
  const u = s.update || {};
  if (u.state !== 'dispo' || !u.canApply || u.planned || updating) { if (u.state !== 'dispo') hideDlg(); return; }
  let dismissed = null; try { dismissed = localStorage.getItem('updDismissed'); } catch {}
  if (dismissed === u.latest || dlgShownFor === u.latest) {
    if ($('#upddlg').classList.contains('show')) fillDlg(u, s.appVersion);   // garde le bon bouton si un téléchargement démarre/finit
    return;
  }
  dlgShownFor = u.latest;
  fillDlg(u, s.appVersion);
  $('#upddlg').classList.add('show');
}
function fillDlg(u, cur){
  $('#dlgTitle').textContent = `YT MP3 v${u.latest} est disponible`;
  $('#dlgSub').textContent = `Tu utilises la v${cur}. La mise à jour prend quelques secondes ; ta bibliothèque et tes réglages sont conservés.` +
    (u.busy ? ' Un téléchargement est en cours : la mise à jour peut attendre qu\'il soit terminé.' : '');
  $('#dlgNotes').innerHTML = (u.notes || []).map(n => `<li>${esc(n)}</li>`).join('');
  $('#dlgGo').textContent = u.busy ? 'Installer à la fin des téléchargements' : 'Installer maintenant';
  $('#dlgGo').onclick = () => startUpdate(u);
}
$('#dlgLater').onclick = () => {
  try { localStorage.setItem('updDismissed', dlgShownFor); } catch {}
  hideDlg(); toast('D\'accord. Le badge en haut reste disponible si tu changes d\'avis.');
};
$('#newver').onclick = () => { show('set'); setTimeout(() => $('#updcard').scrollIntoView({behavior:'smooth'}), 50); };

/* ===================== Mode DJ : deux platines ===================== */
// Graphe audio de chaque platine (contexte « salle ») :
//   lecteur → graves → médiums → aigus → passe-bas → passe-haut ─┬→ volume → crossfader → sortie salle (+ enregistrement)
//                                                                 └→ pré-écoute (0/1) → bus casque → 2e contexte audio → sortie casque
const DJ = { ctx: null, master: null, cueBus: null, cueCtx: null, xf: 0.5, len: 8, mix: null, d: [], rec: null, knobs: [], smp: {} };
const DJ_MAX = 40 * 1048576;   // au-delà (mixtapes), pas de forme d'onde ni d'analyse : lecture et mixage restent possibles
const HOT_COL = ['#f43f5e', '#f59e0b', '#22c55e', '#38bdf8'];
const LSJ = {
  get(k, def){ try { const v = localStorage.getItem(k); return v === null ? def : JSON.parse(v); } catch { return def; } },
  set(k, v){ try { localStorage.setItem(k, JSON.stringify(v)); } catch {} }
};
const djInfo = id => (LSJ.get('djinfo', {}))[id] || null;               // { bpm, b0 } : tempo et position d'un temps
const djInfoSave = (id, v) => { const c = LSJ.get('djinfo', {}); c[id] = v; LSJ.set('djinfo', c); };
const djCuesOf = id => (LSJ.get('djcues', {}))[id] || [null, null, null, null];
const djCuesSave = (id, v) => { const c = LSJ.get('djcues', {}); c[id] = v; LSJ.set('djcues', c); };
const djOut = () => LSJ.get('djout', { main: '', cue: '', player: '' });
async function applyPlayerOut(){
  const o = djOut().player || '';
  for (const a of decks) { try { if (a.setSinkId && (o || a.sinkId)) await a.setSinkId(o); } catch { toast('Sortie du lecteur introuvable : sortie par défaut utilisée', 'err'); break; } }
}
const fr1 = v => (+v).toFixed(1).replace('.', ',');

const IC = {
  phones: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 18v-6a9 9 0 0 1 18 0v6"/><path d="M21 19a2 2 0 0 1-2 2h-1v-6h3zM3 19a2 2 0 0 0 2 2h1v-6H3z"/></svg>',
  loop: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m17 2 4 4-4 4"/><path d="M3 11v-1a4 4 0 0 1 4-4h14"/><path d="m7 22-4-4 4-4"/><path d="M21 13v1a4 4 0 0 1-4 4H3"/></svg>',
  rec: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="6" fill="currentColor"/></svg>',
  keys: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="2" y="6" width="20" height="12" rx="2"/><path d="M6 10h.01M10 10h.01M14 10h.01M18 10h.01M7 14h10"/></svg>'
};

const PAD_FX = [
  { k: 'echo', t: 'ÉCHO', c: '#38bdf8' }, { k: 'rev', t: 'RÉVERB', c: '#a78bfa' }, { k: 'fdown', t: 'FILTRE ▼', c: '#f472b6' }, { k: 'fup', t: 'FILTRE ▲', c: '#fb923c' },
  { k: 'gate', t: 'GATE', c: '#facc15' }, { k: 'roll', t: 'ROLL ½', c: '#4ade80' }, { k: 'kill', t: 'SANS BASSES', c: '#f87171' }, { k: 'brake', t: 'FREIN', c: '#e5e7eb' }
];
const PAD_HELP = { echo: 'Écho calé sur le tempo, tant que tu appuies', rev: 'Réverbération, tant que tu appuies', fdown: 'Le son s’étouffe progressivement, tant que tu appuies', fup: 'Le son devient fin et aigu, tant que tu appuies',
  gate: 'Coupe le son en rythme (croches), tant que tu appuies', roll: 'Répète le dernier demi-temps, tant que tu appuies ; au relâchement, la lecture reprend où elle en serait', kill: 'Coupe les basses, tant que tu appuies', brake: 'Freinage de platine vinyle jusqu’à l’arrêt' };
function djDeckHtml(L){
  const keys = L === 'A' ? ['A', 'Z', 'E', '1-4'] : ['P', 'O', 'I', '7-0'];
  const knob = (cls, attrs, label) => `<div class="knob" data-k="${cls}" title="Glisse vers le haut ou le bas · double-clic : neutre"><svg viewBox="0 0 40 40"><path class="kt"/><path class="ka"/><circle cx="20" cy="20" r="12" class="kb"/><line class="kp" x1="20" y1="20" x2="20" y2="10"/></svg><span>${label}</span></div><input type="range" class="${cls} hid" ${attrs}>`;
  return `<div class="dk-main">
  <div class="dk-head"><div class="dk-cover"><span class="dk-letter">${L}</span></div>
    <div class="dk-meta"><div class="t dk-title">Platine ${L} vide</div><div class="s dk-sub">Charge un morceau avec le bouton ${L} de la bibliothèque</div></div>
    <div class="dk-bpm"><b class="dk-bpmv">--</b><small>BPM</small><div class="dk-beats" title="Temps de la mesure"><i></i><i></i><i></i><i></i></div><div class="dk-key" title="Tonalité (notation Camelot). En vert : compatible avec l'autre platine"></div></div></div>
  <canvas class="dk-wave" title="Clique pour te déplacer dans le morceau"></canvas>
  <div class="dk-time"><span class="dk-cur">0:00</span><span class="dk-rem">-0:00</span></div>
  <div class="dk-mid">
    <div class="jog"><div class="jog-prog"></div>
      <div class="jog-plate tt-rec" title="Fais tourner la molette pour te déplacer dans le morceau"><div class="jog-cover tt-label"><i></i></div><span class="jog-mark"></span></div>
      <div class="jog-info"><b class="tt-ltime">--:--</b></div></div>
    <div class="dk-pitchcol">
      <div class="tt-pitch" title="Pitch : glisse pour changer le tempo (double-clic : 0 %)">PITCH<div class="tt-slot"><div class="tt-knob"></div></div><span class="tt-pv">0,0</span></div>
      <button class="dk-btn dk-sync" title="SYNC (${keys[2]}) : cale le tempo ET les temps sur l'autre platine, et les garde alignés">SYNC</button>
    </div>
  </div>
  <div class="dk-row">
    <button class="dk-btn dk-cue" title="CUE (${keys[1]}) : à l'arrêt, place le point de départ ; en lecture, y revient">CUE</button>
    <button class="dk-btn dk-play" title="Lecture / pause (${keys[0]})"></button>
    <div class="sp"></div>
    <div class="seg mini dk-stem"><button type="button" data-s="orig">Original</button><button type="button" data-s="voix">Voix</button><button type="button" data-s="instru">Instru</button></div>
  </div>
  <div class="dk-padbar"><div class="seg mini dk-pmode"><button type="button" data-m="cue" class="on">REPÈRES</button><button type="button" data-m="loop">BOUCLES</button><button type="button" data-m="fx">EFFETS</button><button type="button" data-m="smp">SAMPLER</button></div></div>
  <div class="dk-pads" data-page="cue" title="Repères (${keys[3]}) : clic sur un repère vide = le placer ; clic = y sauter ; clic droit = l'effacer">
    ${[0, 1, 2, 3].map(n => `<button class="dk-hot" data-h="${n}" style="--hc:${HOT_COL[n]}">REPÈRE ${n + 1}</button>`).join('')}
    ${[1, 2, 4, 8].map(n => `<button class="dk-loop" data-n="${n}" title="Boucle de ${n} temps (re-clic pour sortir)">BOUCLE ${n}</button>`).join('')}
  </div>
  <div class="dk-pads hid" data-page="loop">
    ${[0, 1, 2, 3].map(n => `<button class="pad dk-cl" data-h="${n}" style="--pc:${HOT_COL[n]}" title="Repère + boucle : saute au repère ${n + 1} et boucle à partir de là (re-clic pour sortir de la boucle). Repère vide : il est placé ici. Clic droit : effacer le repère">BOUCLE R${n + 1}<small>4 temps</small></button>`).join('')}
    <button class="pad dk-jmp" data-j="-1" style="--pc:#38bdf8" title="Recule de 4 temps en restant dans le rythme (Maj + clic : 16 temps). Dans une boucle, la boucle recule avec toi">◀ SAUT<small>4 temps</small></button>
    <button class="pad dk-jmp" data-j="1" style="--pc:#38bdf8" title="Avance de 4 temps en restant dans le rythme (Maj + clic : 16 temps). Dans une boucle, la boucle avance avec toi">SAUT ▶<small>4 temps</small></button>
    <button class="pad dk-lsz" data-z="0.5" style="--pc:#a3e635" title="Boucle deux fois plus courte (marche aussi sur la boucle en cours)">BOUCLE ½<small>taille</small></button>
    <button class="pad dk-lsz" data-z="2" style="--pc:#a3e635" title="Boucle deux fois plus longue (marche aussi sur la boucle en cours)">BOUCLE ×2<small>taille</small></button>
  </div>
  <div class="dk-pads hid" data-page="fx">${PAD_FX.map(f => `<button class="pad" data-fx="${f.k}" style="--pc:${f.c}" title="${PAD_HELP[f.k]}">${f.t}</button>`).join('')}</div>
  <div class="dk-pads hid" data-page="smp"></div>
</div>
<div class="dk-strip">
  <div class="chn">${L}</div>
  ${knob('dk-eq', 'data-b="high" min="-26" max="6" step="0.5" value="0"', 'AIGUS')}
  ${knob('dk-eq', 'data-b="mid" min="-26" max="6" step="0.5" value="0"', 'MÉDIUMS')}
  ${knob('dk-eq', 'data-b="low" min="-26" max="6" step="0.5" value="0"', 'GRAVES')}
  ${knob('dk-filt', 'min="-100" max="100" step="1" value="0"', 'FILTRE')}
  ${knob('dk-fx', 'data-fx="echo" min="0" max="100" value="0"', 'ÉCHO')}
  ${knob('dk-fx', 'data-fx="rev" min="0" max="100" value="0"', 'RÉVERB')}
  <button class="dk-btn dk-pfl" title="Pré-écoute au casque : tu entends cette platine dans le casque, la salle ne l'entend que via le crossfader">${IC.phones}</button>
  <div class="vrow2"><div class="vf-slot" title="Volume de la platine (double-clic : 100 %)"><div class="vf-knob"></div></div><canvas class="vu" width="8" height="110"></canvas></div>
  <input type="range" class="dk-vol hid" min="0" max="100" value="100">
  <input type="range" class="dk-tempo hid" min="-8" max="8" step="0.1" value="0">
  <div class="hid"><output data-o="tempo">0,0 %</output><output data-o="filt">—</output><output data-o="echo">—</output><output data-o="rev">—</output><output data-o="high">0 dB</output><output data-o="mid">0 dB</output><output data-o="low">0 dB</output><output data-o="vol">100 %</output></div>
</div>`;
}

/* ---------- Scratch : lecture à la vitesse de la main, en avant comme en arrière ---------- */
// Petit processeur audio : la tête de lecture suit la position de la main avec un ressort amorti,
// ce qui donne le son caractéristique du vinyle qu'on pousse et qu'on tire.
const SCR_SRC = `
class Scratch extends AudioWorkletProcessor {
  constructor(){
    super(); this.buf = null; this.sr = 22050; this.pos = 0; this.target = 0; this.v = 0; this.on = false; this.g = 0; this.n = 0; this.motor = 0; this.mrate = 1;
    this.port.onmessage = e => { const m = e.data;
      if (m.buf) { this.buf = m.buf; this.sr = m.sr; }
      if (m.start !== undefined) { this.pos = this.target = m.start * this.sr; this.v = m.v || 0; this.on = true; this.motor = 0; }
      if (m.target !== undefined) this.target = m.target * this.sr;
      if (m.release) { this.motor = m.motor ? Math.round(0.15 * sampleRate) : 0; this.mrate = m.rate || 1; if (!this.motor) this.on = false; }
    };
  }
  process(_, outs){
    const o = outs[0], L = o[0], R = o[1] || o[0], b = this.buf;
    if (!b) return true;
    const k = this.sr / sampleRate, a = 1 - Math.exp(-1 / (0.006 * sampleRate)), ga = 1 - Math.exp(-1 / (0.004 * sampleRate));
    for (let i = 0; i < L.length; i++) {
      if (this.motor > 0) { this.v += (this.mrate - this.v) * 0.004; if (--this.motor === 0) this.on = false; }
      else if (this.on) { const want = (this.target - this.pos) / this.sr / 0.025; this.v += (Math.max(-8, Math.min(8, want)) - this.v) * a; }
      this.g += ((this.on ? 1 : 0) - this.g) * ga;
      let s = 0;
      if (this.g > 0.0005) {
        this.pos += this.v * k;
        const p = this.pos, i0 = Math.floor(p);
        if (i0 >= 0 && i0 < b.length - 1) { const f = p - i0; s = (b[i0] * (1 - f) + b[i0 + 1] * f) * this.g; }
      }
      L[i] = s; R[i] = s;
    }
    if ((this.n += L.length) >= 1024) { this.n = 0; this.port.postMessage(this.pos / this.sr); }
    return true;
  }
}
registerProcessor('scratch', Scratch);`;
async function djScratchInit(){
  if (DJ.scrInit || !DJ.ctx || !DJ.ctx.audioWorklet) return;
  DJ.scrInit = true;
  try {
    await DJ.ctx.audioWorklet.addModule(URL.createObjectURL(new Blob([SCR_SRC], { type: 'application/javascript' })));
    DJ.d.forEach(d => {
      const n = new AudioWorkletNode(DJ.ctx, 'scratch', { numberOfInputs: 0, outputChannelCount: [2] });
      n.port.onmessage = e => { d.scrPos = e.data; };
      n.connect(d.nodes.low);   // le scratch passe par l'égaliseur, le volume et le crossfader de la platine
      d.scrNode = n;
      if (d.scrBuf) n.port.postMessage({ buf: d.scrBuf.data, sr: d.scrBuf.sr });
    });
  } catch { DJ.scrInit = false; }
}
// Copie du morceau en mémoire (mono 22 kHz, léger) pour pouvoir le jouer dans les deux sens
async function djScratchPrep(d){
  const id = d.id, stem = d.stem; d.scrBuf = null;
  try {
    const raw = await djFetchAll(url(id, stem)); if (!raw || d.id !== id || d.stem !== stem) return;
    const ab = await new OfflineAudioContext(1, 1, 22050).decodeAudioData(raw);
    if (d.id !== id || d.stem !== stem) return;
    let x = ab.getChannelData(0);
    if (ab.numberOfChannels > 1) { const r = ab.getChannelData(1), m = new Float32Array(x.length); for (let i = 0; i < m.length; i++) m[i] = (x[i] + r[i]) / 2; x = m; }
    d.scrBuf = { data: x, sr: ab.sampleRate };
    if (d.scrNode) d.scrNode.port.postMessage({ buf: x, sr: ab.sampleRate });
  } catch {}
}

/* ---------- Pads d'effets ---------- */
function djFxOn(d, k){
  if (!d.id) return;
  djCtx();
  const f = d.fxp || (d.fxp = {});
  if (k === 'echo' || k === 'rev') { f[k] = d[k]; d[k] = Math.max(d[k], 0.6); djApply(d); }
  else if (k === 'fdown' || k === 'fup') {
    f.filt = d.filt; const target = k === 'fdown' ? -88 : 72, t0 = performance.now();
    clearInterval(f.ft); f.ft = setInterval(() => { const x = Math.min(1, (performance.now() - t0) / 1600); d.filt = f.filt + (target - f.filt) * x; djApply(d); }, 30);
  }
  else if (k === 'kill') { d.bassCut = true; djApply(d); }
  else if (k === 'gate') {
    clearInterval(f.gt);
    f.gt = setInterval(() => {
      if (!d.nodes) return;
      const bp = d.bpm ? djBeatPos(d, d.el.currentTime) * 2 : performance.now() / 250, open = (bp - Math.floor(bp)) < 0.5;
      d.nodes.vol.gain.setTargetAtTime(open ? d.vol : 0, DJ.ctx.currentTime, 0.004);
    }, 8);
  }
  else if (k === 'roll') {
    if (!d.bpm) return;
    const p = 60 / d.bpm, t = d.el.currentTime, st = djBeatTime(d, Math.floor(djBeatPos(d, t) * 2) / 2);
    f.roll = { from: t, t0: performance.now(), prev: d.loop };
    d.loop = { n: 0.5, in: st, out: st + p / 2 }; djMeta(d);
  }
  else if (k === 'brake') {
    if (d.el.paused) return;
    const r0 = d.el.playbackRate, t0 = performance.now(); d.el.preservesPitch = false; d.braking = true;
    clearInterval(f.bt);
    f.bt = setInterval(() => {
      const x = Math.min(1, (performance.now() - t0) / 1400);
      d.el.playbackRate = Math.max(0.07, r0 * (1 - x) * (1 - x));
      if (x >= 1) { clearInterval(f.bt); d.el.pause(); d.el.playbackRate = r0; d.el.preservesPitch = true; d.braking = false; }
    }, 20);
  }
}
function djFxOff(d, k){
  const f = d.fxp || {};
  if (k === 'echo' || k === 'rev') { if (f[k] !== undefined) { d[k] = f[k]; delete f[k]; djApply(d); } }
  else if (k === 'fdown' || k === 'fup') { clearInterval(f.ft); if (f.filt !== undefined) { d.filt = f.filt; djApply(d); } }
  else if (k === 'kill') { d.bassCut = false; djApply(d); }
  else if (k === 'gate') { clearInterval(f.gt); if (d.nodes) d.nodes.vol.gain.setTargetAtTime(d.vol, DJ.ctx.currentTime, 0.004); }
  else if (k === 'roll' && f.roll) {
    d.loop = f.roll.prev || null;
    d.el.currentTime = f.roll.from + (performance.now() - f.roll.t0) / 1000 * (d.el.playbackRate || 1); f.roll = null; djMeta(d);
  }
}
// Sampler : sons sound system + sons perso, joués dans la sortie salle (et donc dans l'enregistrement du mix)
let djSmpList = [], djSmpTimer = null, djSmpFull = false;
async function djSmpLoad(){
  try {
    const r = await api('/api/mxsounds', {}); djSmpList = r.sounds || []; djSmpFull = r.voices !== 'preparation'; djSmpRender();
    clearTimeout(djSmpTimer); if (r.voices === 'preparation') djSmpTimer = setTimeout(() => { djSmpLoad(); if (typeof mxSoundsLoad === 'function' && !$('#v-mx').hidden) mxSoundsLoad(); }, 4000);
  } catch {}
}
const SMP_COL = ['#ff4d79', '#f97316', '#facc15', '#22c55e', '#06b6d4', '#9b7bff', '#ec4899', '#a3a3a3'];
DJ.bank = 0;
const smpById = id => djSmpList.find(x => x.id === id);
// Disposition des pads (gardée d'une soirée à l'autre) : 8 emplacements par banque.
// Un son nouveau (import, micro…) prend le premier emplacement libre ; un emplacement libéré reste libre.
const SMP_DEFAULT = ["laser", "rewind", "u:Dancehall DJ Sound Effects/Get Mad Now.wav", "u:Dancehall DJ Sound Effects/Gun Shots.wav", "u:Dancehall DJ Sound Effects/Gunshot-3.wav", "u:Dancehall DJ Sound Effects/Gunshots and Explosion.wav", "u:Dancehall DJ Sound Effects/Gunshots-2.wav", "u:Dancehall DJ Sound Effects/Hey Look Ya.wav", "u:Dancehall DJ Sound Effects/Hey.wav", "u:Dancehall DJ Sound Effects/Horn.wav", "u:Dancehall DJ Sound Effects/Iron Bang.wav", "u:Dancehall DJ Sound Effects/Laser Effect.wav", "u:Dancehall DJ Sound Effects/Laser Effect-2.wav", "u:Dancehall DJ Sound Effects/Laser Effect-3.wav", "u:Dancehall DJ Sound Effects/Laser Effect-4.wav", "u:Dancehall DJ Sound Effects/Laser Shot.wav", "u:Dancehall DJ Sound Effects/Laser Shot-2.wav", "u:Dancehall DJ Sound Effects/Laser Shot-3.wav", "u:Dancehall DJ Sound Effects/Laser Shot-5.wav", "u:Dancehall DJ Sound Effects/Multi-laser.wav", "u:Dancehall DJ Sound Effects/Pull U African.wav", "u:Dancehall DJ Sound Effects/Pull up.wav", "u:Dancehall DJ Sound Effects/Pull Up-2.wav", "u:Dancehall DJ Sound Effects/Siren.wav", "u:Dancehall DJ Sound Effects/Sound Bad.wav", "u:Dancehall DJ Sound Effects/Sound De Big Ting.wav", "u:Dancehall DJ Sound Effects/Vinyl Reverse.wav", "u:Dancehall DJ Sound Effects/Wheel and Come Again.wav", "u:Dancehall DJ Sound Effects/Whoosh.wav", "u:Dancehall DJ Sound Effects/Wicked.wav", "u:Dancehall DJ Sound Effects/Yeah Man.wav"];
function smpLayout(){
  let L = LSJ.get('smplayout', null);
  if (!L || !Array.isArray(L.slots)) {
    // Première fois : ta sélection (parmi les sons présents sur ce PC), puis les autres sons à la suite
    const def = SMP_DEFAULT.filter(id => smpById(id)), rest = djSmpList.map(x => x.id).filter(id => !def.includes(id));
    L = { slots: def.length ? def : rest, known: djSmpList.map(x => x.id), v: 3 };
    if (!djSmpFull) { const t = { slots: L.slots.slice(), known: [] }; while (!t.slots.length || t.slots.length % 8) t.slots.push(null); return t; }   // liste pas encore complète : rien n'est enregistré
  }
  if (L.v !== 3) { L.slots = L.slots.filter(Boolean); L.v = 3; }   // ménage : les pads vides sont retirés, banques de 8
  const known = new Set(L.known);
  djSmpList.forEach(x => {
    if (known.has(x.id)) return;
    known.add(x.id); L.known.push(x.id);
    if (L.slots.includes(x.id)) return;
    const i = L.slots.indexOf(null); if (i >= 0) L.slots[i] = x.id; else L.slots.push(x.id);
  });
  // Son disparu (fichier supprimé) : son emplacement redevient libre — seulement quand la liste est complète
  if (djSmpFull) L.slots = L.slots.map(id => id && smpById(id) ? id : null);
  while (!L.slots.length || L.slots.length % 8) L.slots.push(null);
  LSJ.set('smplayout', L);
  return L;
}
function smpSave(L){ LSJ.set('smplayout', L); djSmpRender(); }
function djSmpRender(){
  const L = smpLayout(), banks = L.slots.length / 8;
  if (DJ.bank >= banks) DJ.bank = banks - 1;
  document.querySelectorAll('.dk-pads[data-page="smp"]').forEach(p => {
    const di = p.closest('#deckB') ? 1 : 0;
    let h = `<div class="smpbanks">${Array.from({ length: banks }, (_, i) => `<button type="button" data-bank="${i}" class="${i === DJ.bank ? 'on' : ''}">BANQUE ${i + 1}</button>`).join('')}<button type="button" data-bankadd title="Ajouter une banque de pads vides">+ BANQUE</button><button type="button" data-voixrec title="Ta voix au micro, ou un texte lu par une voix Windows (« Big up… pull up selecta ! »), avec les effets sound system">🎤 MA VOIX</button><button type="button" data-packimp title="Importer un pack de sons (fichier ZIP téléchargé, ou des sons)">+ IMPORTER</button></div>`;
    for (let k = 0; k < 8; k++) {
      const slot = DJ.bank * 8 + k, x = smpById(L.slots[slot]);
      h += x ? `<button class="pad ${smpOn(x.id, di) ? 'on' : ''}" data-smp="${esc(x.id)}" data-slot="${slot}" style="--pc:${SMP_COL[slot % 8]}" title="Appuie pour jouer, ré-appuie pour arrêter · clic droit : changer ou libérer">${esc(x.label.toUpperCase())}${x.user ? '<small>perso</small>' : x.voice ? '<small>voix</small>' : ''}</button>`
             : `<button class="pad empty" data-slot="${slot}" title="Emplacement libre · clic droit (ou clic) : ajouter un sample">+</button>`;
    }
    p.innerHTML = h;
  });
}
document.addEventListener('click', e => {
  const b = e.target.closest('.smpbanks [data-bank]'); if (b) { DJ.bank = +b.dataset.bank; djSmpRender(); return; }
  if (e.target.closest('.smpbanks [data-bankadd]')) { const L = smpLayout(); L.slots.push(...Array(8).fill(null)); DJ.bank = L.slots.length / 8 - 1; smpSave(L); toast(`Banque ${DJ.bank + 1} ajoutée : clic droit sur un pad pour y mettre un sample`); return; }
  const em = e.target.closest('.dk-pads .pad.empty'); if (em) { smpPick(+em.dataset.slot); return; }
  if (e.target.closest('[data-voixrec]')) voixOpen();
  if (!e.target.closest('#smpmenu')) smpMenuClose();
});
// Menu du clic droit sur un pad
function smpMenuClose(){ const m = $('#smpmenu'); if (m) m.remove(); }
document.addEventListener('contextmenu', e => {
  const pad = e.target.closest('.dk-pads[data-page="smp"] .pad[data-slot]'); if (!pad) return;
  e.preventDefault(); smpMenuClose();
  const slot = +pad.dataset.slot, L = smpLayout(), x = smpById(L.slots[slot]);
  const m = document.createElement('div'); m.id = 'smpmenu'; m.className = 'ctxmenu';
  m.innerHTML = x ? `<div class="cm-h">${esc(x.label)}</div><button data-cm="play">▶ Écouter</button><button data-cm="pick">Changer de sample…</button><button data-cm="free" class="danger">Libérer l'emplacement</button>`
                  : `<div class="cm-h">Emplacement libre</div><button data-cm="pick">Ajouter un sample…</button>`;
  document.body.appendChild(m);
  m.style.left = Math.min(e.clientX, innerWidth - m.offsetWidth - 8) + 'px'; m.style.top = Math.min(e.clientY, innerHeight - m.offsetHeight - 8) + 'px';
  m.onclick = ev => {
    const c = ev.target.closest('[data-cm]'); if (!c) return; smpMenuClose();
    if (c.dataset.cm === 'play' && x) djSmp(x.id, pad.closest('#deckB') ? 1 : 0);
    if (c.dataset.cm === 'pick') smpPick(slot);
    if (c.dataset.cm === 'free') { const L2 = smpLayout(); L2.slots[slot] = null; smpSave(L2); toast('Emplacement libéré (le son reste disponible pour plus tard)'); }
  };
});
document.addEventListener('keydown', e => { if (e.key === 'Escape') smpMenuClose(); });
// Choix d'un sample pour un emplacement
let smpSlot = -1, smpPrevA = new Audio();
function smpPick(slot){ smpSlot = slot; $('#smpq').value = ''; smpPickRender(); $('#smpdlg').classList.add('show'); setTimeout(() => $('#smpq').focus(), 50); }
function smpPickRender(){
  const q = $('#smpq').value.trim().toLowerCase(), L = smpLayout(), groups = {};
  $('#smpdlgt').textContent = `Sample pour la banque ${Math.floor(smpSlot / 8) + 1}, pad ${smpSlot % 8 + 1}`;
  djSmpList.filter(x => !q || x.label.toLowerCase().includes(q) || (x.pack || '').toLowerCase().includes(q)).forEach(x => {
    const g = x.user ? (x.pack || 'Mes sons') : x.voice ? 'Voix d’ambiance' : 'Bruitages YT MP3';
    (groups[g] = groups[g] || []).push(x);
  });
  $('#smplist').innerHTML = Object.keys(groups).map(g => `<div class="mxlh">${esc(g)} <em>${groups[g].length}</em></div>` + groups[g].map(x => {
    const used = L.slots.indexOf(x.id);
    return `<div class="smprow"><button class="ib" data-smpprev="${esc(x.id)}" title="Écouter">${PLAY_IC}</button><span>${esc(x.label)}${used >= 0 ? `<em> · banque ${Math.floor(used / 8) + 1}, pad ${used % 8 + 1}</em>` : ''}</span><button class="btn-ghost sm2" data-smpset="${esc(x.id)}">Choisir</button></div>`;
  }).join('')).join('') || '<div class="empty" style="padding:20px">Aucun son</div>';
}
$('#smpq').oninput = smpPickRender;
$('#smplist').addEventListener('click', e => {
  const pv = e.target.closest('[data-smpprev]');
  if (pv) { smpPrevA.src = '/son/' + encodeURIComponent(pv.dataset.smpprev); smpPrevA.play().catch(() => {}); return; }
  const st = e.target.closest('[data-smpset]'); if (!st) return;
  const L = smpLayout(), id = st.dataset.smpset, old = L.slots.indexOf(id);
  if (old >= 0 && old !== smpSlot) L.slots[old] = null;   // un son n'occupe qu'un pad : il est déplacé
  L.slots[smpSlot] = id; smpSave(L); smpPrevA.pause();
  $('#smpdlg').classList.remove('show'); toast(`« ${smpById(id).label} » placé sur le pad ${smpSlot % 8 + 1} de la banque ${Math.floor(smpSlot / 8) + 1}`);
});
$('#smpclose').onclick = () => { smpPrevA.pause(); $('#smpdlg').classList.remove('show'); };
// Un son du sampler passe par la tranche de SA platine (effets, égaliseur, volume, crossfader, casque),
// exactement comme le morceau de cette platine : un pad de B coupé au crossfader ne sort pas en salle.
async function djSmp(id, deck){
  djCtx(); djPauseMain();
  const di = deck === 1 ? 1 : 0, d = DJ.d[di];
  const s = DJ.smp[id] || (DJ.smp[id] = { on: [null, null] });
  if (s.on[di]) { try { s.on[di].stop(); } catch {} s.on[di] = null; djSmpRender(); return; }
  try {
    if (!s.buf) s.buf = await DJ.ctx.decodeAudioData(await (await fetch('/son/' + encodeURIComponent(id))).arrayBuffer());
    if (!d.nodes) return;
    const src = DJ.ctx.createBufferSource(), g = DJ.ctx.createGain(); g.gain.value = 0.85;
    src.buffer = s.buf; src.connect(g).connect(d.nodes.low); src.start();
    s.on[di] = src; src.onended = () => { if (s.on[di] === src) { s.on[di] = null; djSmpRender(); } };
    djSmpRender();
  } catch { toast('Son illisible', 'err'); }
}
const smpOn = (id, di) => !!(DJ.smp[id] && DJ.smp[id].on[di]);

/* ---------- Boutons rotatifs (pilotent les curseurs cachés : même logique qu'avant) ---------- */
const KNOB_A0 = -135, KNOB_A1 = 135;
function djArc(a0, a1){
  const p = a => [20 + 16 * Math.sin(a * Math.PI / 180), 20 - 16 * Math.cos(a * Math.PI / 180)];
  if (Math.abs(a1 - a0) < 0.5) return '';
  const [x0, y0] = p(Math.min(a0, a1)), [x1, y1] = p(Math.max(a0, a1)), big = Math.abs(a1 - a0) > 180 ? 1 : 0;
  return `M${x0.toFixed(2)} ${y0.toFixed(2)} A16 16 0 ${big} 1 ${x1.toFixed(2)} ${y1.toFixed(2)}`;
}
function djKnobInit(el){
  const inp = el.nextElementSibling, min = +inp.min, max = +inp.max, zero = min < 0 && max > 0 ? 0 : min;
  el.querySelector('.kt').setAttribute('d', djArc(KNOB_A0, KNOB_A1));
  const ang = v => KNOB_A0 + (KNOB_A1 - KNOB_A0) * (v - min) / (max - min);
  el.render = () => {
    const v = +inp.value; if (el.last === v) return; el.last = v;
    el.querySelector('.ka').setAttribute('d', djArc(ang(zero), ang(v)));
    el.querySelector('.kp').setAttribute('transform', `rotate(${ang(v)} 20 20)`);
    el.classList.toggle('kill', inp.classList.contains('dk-eq') && v <= -26);
  };
  let y0 = 0, v0 = 0;
  el.addEventListener('pointerdown', e => { el.setPointerCapture(e.pointerId); y0 = e.clientY; v0 = +inp.value; el.dragging = true; });
  el.addEventListener('pointermove', e => {
    if (!el.dragging) return;
    const st = +inp.step || 1; let v = v0 + (y0 - e.clientY) * (max - min) / 160;
    v = Math.max(min, Math.min(max, Math.round(v / st) * st));
    if (+inp.value !== v) { inp.value = v; inp.dispatchEvent(new Event('input', { bubbles: true })); el.render(); }
  });
  el.addEventListener('pointerup', () => { el.dragging = false; });
  el.addEventListener('dblclick', () => { inp.dispatchEvent(new Event('dblclick')); el.last = null; el.render(); });
  el.render();
  DJ.knobs.push(el);
}
// Fader vertical (volume) : en haut = 100 %
function djFaderInit(slot, inp){
  const knob = slot.querySelector('.vf-knob');
  slot.render = () => { const v = +inp.value; if (slot.last === v) return; slot.last = v; knob.style.top = (6 + (1 - v / 100) * 88) + '%'; };
  const at = e => { const r = slot.getBoundingClientRect(); let v = Math.round((1 - ((e.clientY - r.top) / r.height - 0.06) / 0.88) * 100); v = Math.max(0, Math.min(100, v)); inp.value = v; inp.dispatchEvent(new Event('input', { bubbles: true })); slot.render(); };
  slot.addEventListener('pointerdown', e => { slot.setPointerCapture(e.pointerId); at(e); slot.onpointermove = at; });
  slot.addEventListener('pointerup', () => { slot.onpointermove = null; });
  slot.addEventListener('dblclick', () => { inp.value = 100; inp.dispatchEvent(new Event('input', { bubbles: true })); slot.render(); });
  slot.render(); DJ.knobs.push(slot);
}

/* ---------- Contexte audio, sorties salle / casque ---------- */
function djCtx(){
  if (!DJ.ctx) {
    const C = window.AudioContext || window.webkitAudioContext;
    DJ.ctx = new C({ latencyHint: 'interactive' });
    DJ.master = DJ.ctx.createGain();
    // Limiteur de sortie : empêche la saturation quand les sons du sampler s'ajoutent au morceau
    // (compresseur rapide, puis écrêtage doux en sécurité : la crête ne dépasse jamais 0 dB)
    DJ.lim = DJ.ctx.createDynamicsCompressor(); DJ.lim.knee.value = 0; DJ.lim.attack.value = 0.001; DJ.lim.release.value = 0.15;
    DJ.limOut = DJ.ctx.createWaveShaper(); DJ.limOut.oversample = '2x';
    DJ.master.connect(DJ.lim).connect(DJ.limOut).connect(DJ.ctx.destination); djLimApply();
    DJ.cueBus = DJ.ctx.createMediaStreamDestination();
    DJ.d.forEach(d => {
      const c = DJ.ctx, src = c.createMediaElementSource(d.el);
      const low = c.createBiquadFilter(); low.type = 'lowshelf'; low.frequency.value = 220;
      const mid = c.createBiquadFilter(); mid.type = 'peaking'; mid.frequency.value = 1000; mid.Q.value = 0.8;
      const high = c.createBiquadFilter(); high.type = 'highshelf'; high.frequency.value = 3500;
      const lp = c.createBiquadFilter(); lp.type = 'lowpass'; lp.frequency.value = 20000; lp.Q.value = 1.1;
      const hp = c.createBiquadFilter(); hp.type = 'highpass'; hp.frequency.value = 10; hp.Q.value = 1.1;
      const vol = c.createGain(), xg = c.createGain(), pfl = c.createGain(), sum = c.createGain();
      // Écho : retard réinjecté (feedback) ; réverbération : convolution avec une réponse générée
      const delay = c.createDelay(2), fb = c.createGain(), echoWet = c.createGain();
      const conv = c.createConvolver(), revWet = c.createGain();
      conv.buffer = djImpulse(c, 2.6);
      echoWet.gain.value = 0; revWet.gain.value = 0; fb.gain.value = 0;
      // Original, voix seules et instrumental jouent ensemble, calés : changer de version = changer de volume (sans coupure)
      const gs = {};
      [['orig', src], ['voix', c.createMediaElementSource(d.sv.voix)], ['instru', c.createMediaElementSource(d.sv.instru)]].forEach(([k, s]) => { gs[k] = c.createGain(); s.connect(gs[k]).connect(low); });
      low.connect(mid).connect(high).connect(lp).connect(hp);
      hp.connect(sum);
      hp.connect(delay); delay.connect(fb).connect(delay); delay.connect(echoWet).connect(sum);
      hp.connect(conv).connect(revWet).connect(sum);
      sum.connect(vol).connect(xg).connect(DJ.master);
      sum.connect(pfl).connect(DJ.cueBus);
      const an = c.createAnalyser(); an.fftSize = 512; vol.connect(an);
      d.nodes = { low, mid, high, lp, hp, vol, xg, pfl, delay, fb, echoWet, revWet, an, gs };
      djApply(d); djStemGains(d, true);
    });
    djScratchInit();
    djApplyXf();
    djApplyOutputs();
  }
  if (DJ.ctx.state === 'suspended') DJ.ctx.resume();
  return DJ.ctx;
}
DJ.limOn = LSJ.get('djlim', true);
function djLimApply(){
  if (DJ.lim) {
    DJ.lim.threshold.value = DJ.limOn ? -4 : 0; DJ.lim.ratio.value = DJ.limOn ? 20 : 1;
    if (DJ.limOn && !DJ.limCurve) {   // linéaire jusqu'à 0,8 puis arrondi vers 0,99
      const n = 4096, c = new Float32Array(n);
      for (let i = 0; i < n; i++) { const x = i / (n - 1) * 4 - 2, a = Math.abs(x); c[i] = Math.sign(x) * (a <= 0.8 ? a : 0.8 + 0.19 * Math.tanh((a - 0.8) / 0.19)); }
      DJ.limCurve = c;
    }
    DJ.limOut.curve = DJ.limOn ? DJ.limCurve : null;
  }
  const b = $('#limbtn'); if (!b) return;
  b.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M3 12h3l2-7 3 14 3-10 2 3h5"/><path d="M3 5h18" stroke-dasharray="2 2"/></svg><span>Limiteur ${DJ.limOn ? 'oui' : 'non'}</span>`;
  b.classList.toggle('on', DJ.limOn);
}
async function djApplyOutputs(){
  const o = djOut();
  // On ne change de sortie que si une sortie précise est choisie (ou pour revenir à la sortie par défaut)
  try {
    if (DJ.ctx && DJ.ctx.setSinkId && (o.main || DJ.ctx.sinkId)) await DJ.ctx.setSinkId(o.main || '');
    if (DJ.ctx && DJ.ctx.state === 'suspended') DJ.ctx.resume();
  } catch { toast('Sortie salle introuvable : sortie par défaut utilisée', 'err'); }
  if (o.cue && DJ.ctx) {
    if (!DJ.cueCtx) {
      const C = window.AudioContext || window.webkitAudioContext;
      DJ.cueCtx = new C({ latencyHint: 'interactive' });
      DJ.cueCtx.createMediaStreamSource(DJ.cueBus.stream).connect(DJ.cueCtx.destination);
    }
    try { if (DJ.cueCtx.setSinkId) await DJ.cueCtx.setSinkId(o.cue); } catch { toast('Sortie casque introuvable : vérifie qu’il est allumé et connecté', 'err'); }
    if (DJ.cueCtx.state === 'suspended') DJ.cueCtx.resume();
  } else if (DJ.cueCtx) { DJ.cueCtx.close(); DJ.cueCtx = null; }
}
// Réponse impulsionnelle d'une salle : bruit stéréo qui décroît
function djImpulse(c, sec){
  const len = Math.floor(c.sampleRate * sec), buf = c.createBuffer(2, len, c.sampleRate);
  for (let ch = 0; ch < 2; ch++) { const x = buf.getChannelData(ch); for (let i = 0; i < len; i++) x[i] = (Math.random() * 2 - 1) * Math.pow(1 - i / len, 3.2); }
  return buf;
}
function djApply(d){
  if (!d.nodes) return;
  const t = DJ.ctx.currentTime, n = d.nodes;
  const beat = d.bpm ? 60 / (d.bpm * d.rate) : 0.5;
  n.delay.delayTime.setTargetAtTime(Math.min(1.9, beat * 0.75), t, 0.05);
  n.fb.gain.setTargetAtTime(d.echo ? 0.25 + 0.45 * d.echo : 0, t, 0.02);
  n.echoWet.gain.setTargetAtTime(d.echo * 0.7, t, 0.02);
  n.revWet.gain.setTargetAtTime(d.rev * 0.9, t, 0.03);
  // Pendant un enchaînement calé, les basses d'une platine sont coupées (échange des basses)
  ['low', 'mid', 'high'].forEach(b => n[b].gain.setTargetAtTime(b === 'low' && d.bassCut ? Math.min(d.eq.low, -26) : d.eq[b], t, b === 'low' ? 0.04 : 0.015));
  n.vol.gain.setTargetAtTime(d.vol, t, 0.015);
  // Filtre : à gauche passe-bas de 20 kHz à 200 Hz, à droite passe-haut de 20 Hz à 5 kHz (courbes exponentielles)
  const f = d.filt / 100;
  n.lp.frequency.setTargetAtTime(f < 0 ? 20000 * Math.pow(200 / 20000, -f) : 20000, t, 0.02);
  n.hp.frequency.setTargetAtTime(f > 0 ? 20 * Math.pow(5000 / 20, f) : 10, t, 0.02);
  n.pfl.gain.setTargetAtTime(d.pfl ? 1 : 0, t, 0.01);
}
function djApplyXf(){   // crossfader à puissance constante : pas de creux de volume au milieu
  if (!DJ.ctx) return;
  const t = DJ.ctx.currentTime, x = DJ.xf;
  DJ.d[0].nodes.xg.gain.setTargetAtTime(Math.cos(x * Math.PI / 2), t, 0.015);
  DJ.d[1].nodes.xg.gain.setTargetAtTime(Math.sin(x * Math.PI / 2), t, 0.015);
}
function djPauseAll(){ (DJ.d || []).forEach(d => { if (!d.el.paused) d.el.pause(); }); djStopMix(); }
function djPauseMain(){ if (typeof P !== 'undefined' && P.id && !A().paused) { cancelFade(); A().pause(); } }

/* ---------- Chargement et analyse (forme d'onde, tempo, grille des temps) ---------- */
function djLoad(i, id, stem, quiet){
  const d = DJ.d[i], x = byId(id); if (!x) return;
  if (!quiet) djStopMix();
  d.el.pause();
  d.id = id; d.stem = stemFor(x, stem || 'orig'); d.cue = 0; d.peaks = null; d.loop = null; d.sync = false; d.nudge = 1;
  d.hasStems = !!(x.voix && x.instru); if (TL) TL.pend[d.i] = null;
  ['voix', 'instru'].forEach(k => { const s = d.sv[k]; s.pause(); if (d.hasStems) s.src = url(id, k); else { s.removeAttribute('src'); s.load(); } });
  djStemGains(d, true);
  const inf = djInfo(id); d.bpm = inf ? inf.bpm : null; d.b0 = inf ? inf.b0 : 0; d.key = inf ? inf.key : null;
  d.hot = djCuesOf(id);
  djSetSrc(d, 0, false);
  djMeta(d); djPrepare(d); djRenderLib(true); djRenderSet();
  if (!quiet) toast(`${x.title} chargé sur la platine ${d.L}`);
}
function djSetSrc(d, at, play){
  d.el.src = url(d.id, d.hasStems ? 'orig' : d.stem);
  d.el.defaultPlaybackRate = d.rate * d.nudge; d.el.preservesPitch = true;
  d.el.addEventListener('loadedmetadata', () => {
    d.el.playbackRate = d.rate * d.nudge;
    if (at) d.el.currentTime = at;
    if (play) d.el.play().catch(() => {});
  }, { once: true });
}
// Version entendue (original / voix / instru) : fondu de 30 ms entre les lecteurs qui tournent ensemble
function djStemGains(d, now){
  if (!d.nodes) return;
  const t = DJ.ctx.currentTime;
  ['orig', 'voix', 'instru'].forEach(k => {
    const v = (d.hasStems ? d.stem : 'orig') === k ? 1 : 0, g = d.nodes.gs[k].gain;
    if (now) { g.cancelScheduledValues(t); g.value = v; } else g.setTargetAtTime(v, t, 0.01);
  });
}
// Les lecteurs voix et instru suivent le lecteur principal : lecture, pause, vitesse, position
function djStemFollow(d, hard){
  if (!d.hasStems || !d.nodes) return;
  const m = d.el, run = !m.paused && !d.jog;
  ['voix', 'instru'].forEach(k => {
    const s = d.sv[k];
    if (!run) { if (!s.paused) s.pause(); if (hard && s.readyState) s.currentTime = m.currentTime; return; }
    s.preservesPitch = m.preservesPitch;
    if (s.paused) { s.currentTime = m.currentTime; s.playbackRate = m.playbackRate; s.play().catch(() => {}); return; }
    if (s.seeking) return;
    const e = m.currentTime - s.currentTime;
    if (hard || Math.abs(e) > 0.1) { s.currentTime = m.currentTime; s.playbackRate = m.playbackRate; }
    else s.playbackRate = m.playbackRate * (1 + Math.max(-0.04, Math.min(0.04, e * 0.8)));   // rattrape les petits écarts sans à-coup
  });
}
setInterval(() => DJ.d.forEach(d => djStemFollow(d)), 40);

// Récupère tout le fichier par morceaux (le moteur envoie 2 Mo maximum par requête)
async function djFetchAll(u, max = DJ_MAX){
  const parts = []; let got = 0, total = null;
  while (total === null || got < total) {
    const r = await fetch(u, { headers: { Range: `bytes=${got}-` } });
    if (!r.ok) return null;
    const m = (r.headers.get('Content-Range') || '').match(/\/(\d+)$/);
    total = m ? +m[1] : null;
    if (total && total > max) return null;
    const b = new Uint8Array(await r.arrayBuffer());
    if (!b.length) break;
    parts.push(b); got += b.length;
    if (total === null) break;
  }
  const out = new Uint8Array(got); let o = 0;
  parts.forEach(p => { out.set(p, o); o += p.length; });
  return out.buffer;
}
// Décode un fichier en 11 kHz mono (léger) ; null si trop long ou illisible
async function djDecode(u, max){
  const buf = await djFetchAll(u, max);
  if (!buf) return null;
  const ab = await new OfflineAudioContext(1, 1, 11025).decodeAudioData(buf);
  let mono = ab.getChannelData(0);
  if (ab.numberOfChannels > 1) { const r = ab.getChannelData(1); const m = new Float32Array(mono.length); for (let i = 0; i < m.length; i++) m[i] = (mono[i] + r[i]) / 2; mono = m; }
  return { mono, sr: ab.sampleRate };
}
// Tempo et tonalité se calculent sur l'original (les voix seules n'ont pas de rythme fiable)
// Énergie de 1 à 10 : volume du corps du morceau, densité des attaques, brillance et tempo (estimation)
function djEnergy(mono, sr, bpm){
  const n = mono.length, a = Math.floor(n * 0.15), b = Math.floor(n * 0.85), hop = Math.round(sr * 0.05);
  if (b - a < hop * 20) return null;
  const env = []; let zc = 0, cnt = 0;
  for (let i = a; i + hop <= b; i += hop) {
    let e = 0;
    for (let j = i; j < i + hop; j++) { const v = mono[j]; e += v * v; if (j > i && (v >= 0) !== (mono[j - 1] >= 0)) zc++; }
    env.push(Math.sqrt(e / hop)); cnt += hop;
  }
  const srt = [...env].sort((x, y) => x - y), med = srt[Math.floor(srt.length / 2)] || 1e-6;
  const db = 20 * Math.log10(med + 1e-9);
  let on = 0; for (let i = 1; i < env.length; i++) if (env[i] > env[i - 1] * 1.25 + med * 0.05) on++;
  const secs = env.length * 0.05, dens = on / secs, zcr = zc / cnt;
  const cl = v => Math.max(0, Math.min(1, v));
  const t = bpm ? (bpm < 80 ? bpm * 2 : bpm) : 110;   // un 70 BPM « demi-temps » compte comme 140
  const x = 0.35 * cl((db + 26) / 16) + 0.3 * cl(dens / 6) + 0.2 * cl((zcr - 0.02) / 0.12) + 0.15 * cl((t - 85) / 60);
  return Math.max(1, Math.min(10, Math.round(1 + 9 * x)));
}
function djAnalyseMono(id, mono, sr){
  const inf = Object.assign({}, djInfo(id) || {});
  if (!inf.bpm) { const r = djRhythm(mono, sr); if (r) Object.assign(inf, r); }
  if (!inf.key) { const k = djKey(mono, sr); if (k) inf.key = k; }
  if (!inf.e) { const e = djEnergy(mono, sr, inf.bpm); if (e) inf.e = e; }
  inf.v = 3;
  djInfoSave(id, inf);
  return inf;
}
/* ---------- Préparation d'une platine : UN téléchargement, UN décodage, calculs dans un fil à part ----------
   (avant : le fichier était téléchargé et décodé deux fois, et les calculs bloquaient la fenêtre → lecture saccadée sur un PC modeste) */
function djWorkBody(m){
  const x = m.L;
  if (m.R) for (let i = 0; i < x.length; i++) x[i] = (x[i] + m.R[i]) / 2;
  let a = x, sr = m.sr;
  const nd0 = m.need || {};
  if (!m.peaks && !nd0.rhythm && !nd0.key && !nd0.energy) return { mono: x };
  if (sr >= 20000) { const n = x.length >> 1; a = new Float32Array(n); for (let i = 0; i < n; i++) a[i] = (x[2 * i] + x[2 * i + 1]) / 2; sr = sr / 2; }   // 11 kHz pour l'analyse
  const out = { mono: x }, nd = m.need || {};
  if (m.peaks) { out.peaks = djPeaks(a, 1200); out.zp = djZoomPeaks(a, sr); }
  if (nd.rhythm) out.r = djRhythm(a, sr);
  if (nd.key) out.key = djKey(a, sr);
  if (nd.energy) out.en = djEnergy(a, sr, (out.r && out.r.bpm) || m.bpm0 || 0);
  return out;
}
let djWUrl = null;
function djWork(m){
  const tr = [m.L.buffer].concat(m.R ? [m.R.buffer] : []);
  return new Promise(res => {
    let w = null;
    try {
      if (!djWUrl) {
        const src = [djFFT, djKey, djRhythm, djPeaks, djZoomPeaks, djEnergy, djWorkBody].map(f => f.toString()).join('\n')
          + `\nconst NOTE_FR = ${JSON.stringify(NOTE_FR)}, KS_MAJ = ${JSON.stringify(KS_MAJ)}, KS_MIN = ${JSON.stringify(KS_MIN)};`
          + `\nonmessage = e => { const o = djWorkBody(e.data), t = [o.mono.buffer]; if (o.peaks) t.push(o.peaks.buffer, o.zp.all.buffer, o.zp.low.buffer); postMessage(o, t); };`;
        djWUrl = URL.createObjectURL(new Blob([src], { type: 'text/javascript' }));
      }
      w = new Worker(djWUrl);
      w.onmessage = e => { w.terminate(); res(e.data); };
      w.onerror = ev => { ev.preventDefault(); w.terminate(); res(djWorkBody(m)); };   // secours : calcul dans la fenêtre
      w.postMessage(m, tr);
    } catch { if (w) w.terminate(); res(djWorkBody(m)); }
  });
}
/* Formes d'onde gardées sur le PC (IndexedDB, ~60 Ko par morceau) : un morceau déjà analysé se charge sans relire le fichier */
let waveDbP = null;
function waveDb(){
  return waveDbP || (waveDbP = new Promise((res, rej) => {
    const r = indexedDB.open('ytmp3', 1);
    r.onupgradeneeded = () => r.result.createObjectStore('wave');
    r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error);
  }));
}
async function waveGet(k){
  try { const db = await waveDb(); return await new Promise(res => { const q = db.transaction('wave').objectStore('wave').get(k); q.onsuccess = () => res(q.result || null); q.onerror = () => res(null); }); }
  catch { return null; }
}
async function wavePut(k, v){ try { const db = await waveDb(); db.transaction('wave', 'readwrite').objectStore('wave').put(v, k); } catch {} }
const waveQ8 = a => { const o = new Uint8Array(a.length); for (let i = 0; i < a.length; i++) o[i] = Math.round(Math.max(0, Math.min(1, a[i])) * 255); return o; };
const waveF32 = a => { const o = new Float32Array(a.length); for (let i = 0; i < a.length; i++) o[i] = a[i] / 255; return o; };
const wavePack = (peaks, zp) => ({ p: waveQ8(peaks), a: waveQ8(zp.all), l: waveQ8(zp.low), fps: zp.fps });
const waveUnpack = w => ({ peaks: waveF32(w.p), zp: { all: waveF32(w.a), low: waveF32(w.l), fps: w.fps } });
// Rien ne joue (ni platines, ni lecteur, ni Auto-DJ) : bon moment pour les travaux lourds
const djIdle = () => !DJ.auto && !DJ.prep && DJ.d.every(x => !x.id || x.el.paused) && decks.every(a => a.paused);
// Copie mono 22 kHz pour le scratch : préparée seulement quand rien ne joue, ou quand on touche le disque
async function djScratchLoad(d){
  const id = d.id, stem = d.stem, k = id + '|' + stem;
  if (!id || d.scrBuf || d.scrLoading === k) return;
  d.scrLoading = k;
  try {
    const raw = await djFetchAll(url(id, stem)); if (!raw || d.id !== id || d.stem !== stem) return;
    const ab = await new OfflineAudioContext(1, 1, 22050).decodeAudioData(raw); if (d.id !== id || d.stem !== stem) return;
    const L = new Float32Array(ab.getChannelData(0)), R = ab.numberOfChannels > 1 ? new Float32Array(ab.getChannelData(1)) : null;
    const o = await djWork({ L, R, sr: ab.sampleRate });
    if (d.id !== id || d.stem !== stem) return;
    d.scrBuf = { data: o.mono, sr: ab.sampleRate };
    if (d.scrNode) d.scrNode.port.postMessage({ buf: o.mono, sr: ab.sampleRate });
  } catch {} finally { if (d.scrLoading === k) d.scrLoading = null; }
}
setInterval(() => { if (djIdle()) { const d = DJ.d.find(x => x.id && !x.scrBuf && !x.scrLoading); if (d) djScratchLoad(d); } }, 2000);
async function djPrepare(d){
  const id = d.id, stem = d.stem; d.scrBuf = null;
  const same = () => d.id === id && d.stem === stem;
  try {
    // Déjà analysé : forme d'onde lue dans le cache, aucun téléchargement ni décodage
    const inf0 = djInfo(id) || {};
    if (!(stem === 'orig' && (!d.bpm || !d.key || !inf0.e))) {
      const w = await waveGet(id + '|' + stem);
      if (!same()) return;
      if (w) { const u = waveUnpack(w); d.peaks = u.peaks; d.zp = u.zp; djMeta(d); djMeta(DJ.d[1 - d.i]); djRenderLib(true); djRenderSet(); return; }
    }
    const raw = await djFetchAll(url(id, stem));
    if (!same()) return;
    if (!raw) { d.peaks = 'x'; return; }   // fichier trop long (mixtape) : lecture sans forme d'onde
    const ab = await new OfflineAudioContext(1, 1, 22050).decodeAudioData(raw);
    if (!same()) return;
    const inf = djInfo(id) || {};
    const ana = stem === 'orig' && (!d.bpm || !d.key || !inf.e);
    const need = ana ? { rhythm: !inf.bpm, key: !inf.key, energy: !inf.e } : {};
    const L = new Float32Array(ab.getChannelData(0)), R = ab.numberOfChannels > 1 ? new Float32Array(ab.getChannelData(1)) : null;
    const o = await djWork({ L, R, sr: ab.sampleRate, need, bpm0: inf.bpm || 0, peaks: true });
    if (!same()) return;
    d.scrBuf = { data: o.mono, sr: ab.sampleRate };
    if (d.scrNode) d.scrNode.port.postMessage({ buf: o.mono, sr: ab.sampleRate });
    d.peaks = o.peaks; d.zp = o.zp;
    wavePut(id + '|' + stem, wavePack(o.peaks, o.zp));
    if (ana || stem === 'orig') {
      const ni = Object.assign({}, djInfo(id) || {});
      if (o.r) Object.assign(ni, o.r); if (o.key) ni.key = o.key; if (o.en) ni.e = o.en;
      if (stem === 'orig') ni.v = 4;   // v4 : tempo, tonalité, énergie ET forme d'onde en cache
      djInfoSave(id, ni);
      d.bpm = ni.bpm || null; d.b0 = ni.b0 || 0; d.key = ni.key || null;
    }
    djMeta(d); djMeta(DJ.d[1 - d.i]); djRenderLib(true); djRenderSet();
  } catch { if (d.id === id) d.peaks = 'x'; }
}
async function djAnalyse(d){
  const id = d.id, stem = d.stem;
  try {
    const r = await djDecode(url(id, stem));
    if (d.id !== id || d.stem !== stem) return;
    if (!r) { d.peaks = 'x'; return; }
    d.peaks = djPeaks(r.mono, 1200); d.zp = djZoomPeaks(r.mono, r.sr);
    if (stem === 'orig' && (!d.bpm || !d.key || !(djInfo(id) || {}).e)) {
      const inf = djAnalyseMono(id, r.mono, r.sr);
      d.bpm = inf.bpm || null; d.b0 = inf.b0 || 0; d.key = inf.key || null;
    }
    djMeta(d); djMeta(DJ.d[1 - d.i]); djRenderLib(true); djRenderSet();
  } catch { if (d.id === id) d.peaks = 'x'; }
}

/* ---------- Tonalité : profil de chroma (12 notes) comparé aux 24 gammes (Krumhansl) ---------- */
const NOTE_FR = ['Do', 'Do♯', 'Ré', 'Mi♭', 'Mi', 'Fa', 'Fa♯', 'Sol', 'La♭', 'La', 'Si♭', 'Si'];
const KS_MAJ = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88];
const KS_MIN = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17];
function djFFT(re, im){
  const n = re.length;
  for (let i = 1, j = 0; i < n; i++) { let bit = n >> 1; for (; j & bit; bit >>= 1) j ^= bit; j ^= bit; if (i < j) { [re[i], re[j]] = [re[j], re[i]]; [im[i], im[j]] = [im[j], im[i]]; } }
  for (let len = 2; len <= n; len <<= 1) {
    const ang = -2 * Math.PI / len, wr = Math.cos(ang), wi = Math.sin(ang);
    for (let i = 0; i < n; i += len) {
      let cr = 1, ci = 0;
      for (let k = 0; k < len / 2; k++) {
        const a = i + k, b = a + len / 2, tr = re[b] * cr - im[b] * ci, ti = re[b] * ci + im[b] * cr;
        re[b] = re[a] - tr; im[b] = im[a] - ti; re[a] += tr; im[a] += ti;
        const nr = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = nr;
      }
    }
  }
}
function djKey(x, sr){
  const N = 4096, len = Math.min(x.length, Math.floor(sr * 120)), start = Math.max(0, Math.floor((x.length - len) / 2));
  const frames = Math.floor(len / N); if (frames < 8) return null;
  const chroma = new Float64Array(12), re = new Float64Array(N), im = new Float64Array(N), win = new Float64Array(N);
  for (let i = 0; i < N; i++) win[i] = 0.5 - 0.5 * Math.cos(2 * Math.PI * i / (N - 1));
  const kMin = Math.ceil(60 * N / sr), kMax = Math.floor(2100 * N / sr), pcOf = new Int8Array(kMax + 1);
  for (let k = kMin; k <= kMax; k++) pcOf[k] = ((Math.round(12 * Math.log2(k * sr / N / 440)) + 69) % 12 + 12) % 12;
  for (let f = 0; f < frames; f++) {
    const o = start + f * N;
    for (let i = 0; i < N; i++) { re[i] = x[o + i] * win[i]; im[i] = 0; }
    djFFT(re, im);
    let tot = 0; const fr = new Float64Array(12);
    for (let k = kMin; k <= kMax; k++) { const m = Math.sqrt(re[k] * re[k] + im[k] * im[k]); fr[pcOf[k]] += m; tot += m; }
    if (tot > 0) for (let p = 0; p < 12; p++) chroma[p] += fr[p] / tot;   // chaque trame compte pareil
  }
  const corr = (a, b) => { const ma = a.reduce((s, v) => s + v, 0) / 12, mb = b.reduce((s, v) => s + v, 0) / 12; let n = 0, da = 0, db = 0; for (let i = 0; i < 12; i++) { n += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) ** 2; db += (b[i] - mb) ** 2; } return n / Math.sqrt(da * db || 1); };
  let best = -2, key = null;
  for (let tonic = 0; tonic < 12; tonic++) for (const minor of [false, true]) {
    const prof = minor ? KS_MIN : KS_MAJ, rot = Array.from({ length: 12 }, (_, i) => prof[(i - tonic + 12) % 12]);
    const c = corr(Array.from(chroma), rot);
    if (c > best) { best = c; key = { tonic, minor }; }
  }
  if (best < 0.45) return { cam: '', name: '', none: true };
  const camMaj = pc => ((pc * 7) % 12 + 7) % 12 + 1;
  const num = key.minor ? camMaj((key.tonic + 3) % 12) : camMaj(key.tonic);
  return { cam: num + (key.minor ? 'A' : 'B'), name: NOTE_FR[key.tonic] + (key.minor ? ' mineur' : ' majeur') };
}
// Compatibilité harmonique (roue de Camelot) : même case, voisine (±1), ou relative (A↔B)
function djKeyOk(a, b){
  if (!a || !b || !a.cam || !b.cam) return false;
  const na = parseInt(a.cam), nb = parseInt(b.cam), la = a.cam.slice(-1), lb = b.cam.slice(-1);
  if (na === nb) return true;
  return la === lb && (Math.abs(na - nb) === 1 || Math.abs(na - nb) === 11);
}
// Forme d'onde détaillée : 100 points par seconde, niveau total + part des basses (pour la couleur)
function djZoomPeaks(x, sr){
  const hop = Math.max(1, Math.round(sr / 100)), n = Math.floor(x.length / hop), all = new Float32Array(n), low = new Float32Array(n);
  const k = 1 - Math.exp(-2 * Math.PI * 180 / sr); let lp = 0, mx = 0;
  for (let i = 0; i < n; i++) {
    let a = 0, l = 0;
    for (let j = i * hop, e = j + hop; j < e; j++) { const v = x[j]; lp += k * (v - lp); const av = v < 0 ? -v : v, al = lp < 0 ? -lp : lp; if (av > a) a = av; if (al > l) l = al; }
    all[i] = a; low[i] = l; if (a > mx) mx = a;
  }
  if (mx > 0) for (let i = 0; i < n; i++) { all[i] /= mx; low[i] = Math.min(all[i], low[i] / mx * 1.4); }
  return { all, low, fps: sr / hop };
}
function djPeaks(x, n){
  const step = Math.max(1, Math.floor(x.length / n)), p = new Float32Array(n); let mx = 0;
  for (let i = 0; i < n; i++) {
    let m = 0; const s = i * step, e = Math.min(x.length, s + step);
    for (let j = s; j < e; j += 2) { const v = Math.abs(x[j]); if (v > m) m = v; }
    p[i] = m; if (m > mx) mx = m;
  }
  if (mx > 0) for (let i = 0; i < n; i++) p[i] /= mx;
  return p;
}
// Tempo (autocorrélation de l'enveloppe d'attaques) et grille des temps (décalage qui aligne le mieux les attaques)
function djRhythm(x, sr){
  const hop = 64, win = 256;
  const len = Math.min(x.length, Math.floor(sr * 90)), start = Math.max(0, Math.floor((x.length - len) / 2));
  const nF = Math.floor((len - win) / hop); if (nF < 400) return null;
  // Copie filtrée passe-bas 150 Hz (biquad) : le rythme se lit surtout dans la grosse caisse et la basse
  const lowx = new Float32Array(len);
  { const w = 2 * Math.PI * 150 / sr, al = Math.sin(w) / (2 * 0.707), c = Math.cos(w), a0 = 1 + al;
    const b0 = (1 - c) / 2 / a0, b1 = (1 - c) / a0, b2 = b0, a1 = -2 * c / a0, a2 = (1 - al) / a0;
    let x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    for (let i = 0; i < len; i++) { const xi = x[start + i], y = b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2; x2 = x1; x1 = xi; y2 = y1; y1 = y; lowx[i] = y; } }
  const onsetOf = (sig, off) => {
    const env = new Float32Array(nF), o2 = new Float32Array(nF); let m = 0;
    for (let f = 0; f < nF; f++) { let s = 0; const o = off + f * hop; for (let j = 0; j < win; j++) { const v = sig[o + j]; s += v * v; } env[f] = Math.sqrt(s / win); }
    for (let f = 1; f < nF; f++) { const dv = env[f] - env[f - 1]; o2[f] = dv > 0 ? dv : 0; m += o2[f]; }
    m = m / nF || 1; for (let f = 0; f < nF; f++) o2[f] /= m;
    return o2;
  };
  const onFull = onsetOf(x, start), onLow = onsetOf(lowx, 0);
  const on = new Float32Array(nF), onc = new Float32Array(nF); let mean = 0;
  for (let f = 0; f < nF; f++) { on[f] = 1.5 * onLow[f] + onFull[f]; mean += on[f]; }
  mean /= nF; for (let f = 0; f < nF; f++) onc[f] = on[f] - mean;
  const fd = hop / sr, minL = Math.floor(60 / 200 / fd), maxL = Math.ceil(60 / 60 / fd);
  const ac = new Float32Array(2 * maxL + 2);
  for (let L = minL - 1; L <= Math.min(2 * maxL + 1, nF - 1); L++) { let s = 0; for (let f = 0; f + L < nF; f++) s += onc[f] * onc[f + L]; ac[L] = s / (nF - L); }
  let best = -Infinity, bL = 0;
  for (let L = minL; L <= maxL; L++) { const sc = ac[L] + 0.5 * ac[2 * L]; if (sc > best) { best = sc; bL = L; } }
  if (!bL || best <= 0) return null;
  const a = ac[bL - 1], b = ac[bL], c = ac[bL + 1], den = a - 2 * b + c;
  let bpm = 60 / ((bL + (den ? 0.5 * (a - c) / den : 0)) * fd);
  while (bpm < 75) bpm *= 2; while (bpm >= 165) bpm /= 2;
  bpm = Math.round(bpm * 10) / 10;
  // Grille : on teste 96 décalages sur une période et on garde celui qui tombe le plus sur les attaques
  const per = 60 / bpm / fd; let bo = 0, bs = -1;
  for (let s = 0; s < 96; s++) {
    const off = s / 96 * per; let sum = 0;
    for (let k = off; k < nF - 1; k += per) { const i = Math.round(k); sum += on[i] + 0.5 * (on[i - 1] || 0) + 0.5 * on[i + 1]; }
    if (sum > bs) { bs = sum; bo = off; }
  }
  const period = 60 / bpm;
  let b0 = (start / sr + bo * fd) % period;
  return { bpm, b0: Math.round(b0 * 10000) / 10000 };
}
// Position dans la grille : nombre de temps écoulés (décimal) à un instant du morceau
const djBeatPos = (d, t) => d.bpm ? (t - d.b0) / (60 / d.bpm) : 0;
const djBeatTime = (d, n) => d.b0 + n * 60 / d.bpm;   // instant du n-ième temps
const djQuant = (d, t) => d.bpm ? djBeatTime(d, Math.round(djBeatPos(d, t))) : t;

/* ---------- Affichage ---------- */
function djMeta(d){
  const x = byId(d.id), q = s => d.root.querySelector(s);
  djPlayIcon(d);
  if (!x) return;
  q('.dk-title').textContent = x.title;
  q('.dk-sub').textContent = x.uploader + (d.stem === 'voix' ? ' · Voix seules' : d.stem === 'instru' ? ' · Instrumental' : '');
  const cv = coverUrl(x.vid, x.thumb), cov = q('.dk-cover'), lbl = q('.tt-label');
  cov.style.backgroundImage = cv ? `url('${cv.replace(/'/g, '%27')}')` : '';
  lbl.style.removeProperty('--lbl'); lbl.classList.add('nocover');
  lbl.querySelector('i').textContent = (x.uploader || '').slice(0, 14).toUpperCase();
  if (cv) { const im = new Image(); im.onload = () => { if (d.id !== x.id) return; lbl.style.setProperty('--lbl', `url('${cv.replace(/'/g, '%27')}')`); lbl.classList.remove('nocover'); lbl.querySelector('i').textContent = ''; }; im.src = cv; }
  q('.dk-bpmv').textContent = d.bpm ? fr1(d.bpm * d.rate) : '--';
  d.root.querySelectorAll('.dk-stem button').forEach(b => {
    b.disabled = b.dataset.s !== 'orig' && !x[b.dataset.s];
    b.classList.toggle('on', b.dataset.s === d.stem);
  });
  d.root.querySelectorAll('.dk-hot').forEach(b => b.classList.toggle('set', d.hot[+b.dataset.h] !== null));
  const kel = q('.dk-key'), o = DJ.d[1 - d.i];
  kel.innerHTML = d.key && d.key.cam ? `<b>${d.key.cam}</b>${d.key.name}` : '';
  kel.classList.toggle('ok', !!(o && o.id && djKeyOk(d.key, o.key)));
  d.root.querySelectorAll('.dk-loop').forEach(b => b.classList.toggle('on', !!d.loop && d.loop.n === +b.dataset.n && d.loop.cue === undefined));
  d.root.querySelectorAll('.dk-cl').forEach(b => { const n = +b.dataset.h; b.classList.toggle('set', d.hot[n] !== null); b.classList.toggle('on', !!d.loop && d.loop.cue === n); b.querySelector('small').textContent = djBeats(d.lsz); });
  d.root.querySelectorAll('.dk-lsz small').forEach(x => { x.textContent = djBeats(d.lsz); });
  q('.dk-sync').classList.toggle('on', d.sync);
  q('.dk-pfl').classList.toggle('on', d.pfl);
}
function djPlayIcon(d){
  d.root.querySelector('.dk-play').innerHTML = d.el.paused ? I.play : I.pause;
  d.root.classList.toggle('on', !d.el.paused);
  if (!DJ.mix) djMixBtn();
}
function djSetTempoUI(d){
  const v = (d.rate - 1) * 100, q = s => d.root.querySelector(s);
  q('.dk-tempo').value = v;
  q('.tt-knob').style.top = (50 + Math.max(-8, Math.min(8, v)) / 8 * 44) + '%';
  q('.tt-pv').textContent = (v > 0.04 ? '+' : '') + fr1(v);
  q('output[data-o="tempo"]').textContent = `${v > 0.04 ? '+' : ''}${fr1(v)} %`;
  q('.dk-bpmv').textContent = d.bpm ? fr1(d.bpm * d.rate) : '--';
}
// Forme d'onde : partie jouée, boucle, hot cues, point CUE, tête de lecture ; indicateur des 4 temps
function djJog(d){
  const q = s => d.root.querySelector(s), el = d.el, dur = el.duration || 0, cur = d.jog && d.jog.scr && d.scrPos != null ? d.scrPos : (el.currentTime || 0);
  q('.tt-rec').style.transform = `rotate(${(cur * 200) % 360}deg)`;   // molette : 200°/s, comme un vinyle 33 tours
  q('.jog-prog').style.setProperty('--p', (dur ? Math.min(100, cur / dur * 100) : 0).toFixed(2) + '%');
  const tm = d.id ? '-' + fmtT(Math.max(0, dur - cur)) : '--:--';
  const lt = q('.tt-ltime'); if (lt.textContent !== tm) lt.textContent = tm;
  // Vumètre
  const vu = q('.vu'), g = vu.getContext('2d');
  let lv = 0;
  if (d.nodes && !el.paused) { const b = d.buf || (d.buf = new Float32Array(d.nodes.an.fftSize)); d.nodes.an.getFloatTimeDomainData(b); for (let i = 0; i < b.length; i++) { const v = Math.abs(b[i]); if (v > lv) lv = v; } }
  d.vu = Math.max(lv, (d.vu || 0) * 0.9);
  const segs = 22, on = Math.round(Math.min(1, d.vu) * segs);
  g.clearRect(0, 0, 8, 110);
  for (let k = 0; k < segs; k++) { g.fillStyle = k < on ? (k > 18 ? '#ef4444' : k > 14 ? '#facc15' : '#22c55e') : '#1c1f26'; g.fillRect(0, 110 - (k + 1) * 5, 8, 4); }
}
// Formes d'onde zoomées qui défilent (± 5 s), grille des temps, mesures, repères
function djZoom(d){
  const cv = $(d.i ? '#zwB' : '#zwA'), w = cv.clientWidth, h = cv.clientHeight, r = devicePixelRatio || 1;
  if (!w) return;
  if (cv.width !== Math.round(w * r)) { cv.width = Math.round(w * r); cv.height = Math.round(h * r); }
  const g = cv.getContext('2d'); g.setTransform(r, 0, 0, r, 0, 0); g.clearRect(0, 0, w, h);
  const col = d.i ? '#9b7bff' : '#ff4d79', cur = d.el.currentTime || 0, span = 5 * (d.el.playbackRate || 1), x0 = cur - span, pps = w / (2 * span), mid = h / 2;
  if (d.zp && d.id) {
    const z = d.zp;
    for (let px = 0; px < w; px += 2) {
      const t = x0 + px / pps, i = Math.floor(t * z.fps);
      if (i < 0 || i >= z.all.length) continue;
      const a = z.all[i] * (mid - 3), l = z.low[i] * (mid - 3), past = t < cur;
      g.fillStyle = past ? '#3b3f4b' : '#cbd5e1'; g.fillRect(px, mid - a, 1.6, 2 * a);
      g.fillStyle = past ? '#4b2a3a' : col; g.fillRect(px, mid - l, 1.6, 2 * l);
    }
    if (d.bpm) {
      const p = 60 / d.bpm, n0 = Math.ceil((x0 - d.b0) / p);
      for (let n = n0; ; n++) {
        const t = d.b0 + n * p; if (t > cur + span) break;
        const x = (t - x0) * pps, bar = ((n % 4) + 4) % 4 === 0;
        g.fillStyle = bar ? '#ffffffaa' : '#ffffff30'; g.fillRect(x, bar ? 0 : h - 6, bar ? 1.5 : 1, bar ? h : 6);
      }
    }
    d.hot.forEach((t, n) => { if (t === null || t < x0 || t > cur + span) return; const x = (t - x0) * pps; g.fillStyle = HOT_COL[n]; g.fillRect(x, 0, 2, h); g.fillRect(x, 0, 10, 10); });
    if (d.loop) { g.fillStyle = '#22c55e33'; g.fillRect((d.loop.in - x0) * pps, 0, (d.loop.out - d.loop.in) * pps, h); }
  } else {
    g.fillStyle = '#5b6070'; g.font = '12px Segoe UI, system-ui'; g.fillText(d.id ? (d.peaks === 'x' ? 'Forme d’onde indisponible (fichier trop long)' : 'Analyse…') : `Platine ${d.L} vide`, 12, mid + 4);
  }
  g.fillStyle = '#fff'; g.fillRect(w / 2 - 1, 0, 2, h);
  g.fillStyle = col; g.font = 'bold 11px Segoe UI, system-ui'; g.fillText(d.L, 6, 14);
}
function djDraw(){
  if (!$('#v-dj').hidden) { DJ.d.forEach(djJog); DJ.d.forEach(djZoom); DJ.knobs.forEach(k => k.render()); }
  if (DJ.lim) { const w = DJ.limOn && DJ.lim.reduction < -1; if (w !== DJ.limWork) { DJ.limWork = w; $('#limbtn').classList.toggle('work', w); } }
  if (!$('#v-dj').hidden) DJ.d.forEach(d => {
    const cv = d.root.querySelector('.dk-wave'), w = cv.clientWidth, h = cv.clientHeight, r = devicePixelRatio || 1;
    if (!w) return;
    if (cv.width !== Math.round(w * r)) { cv.width = Math.round(w * r); cv.height = Math.round(h * r); }
    const g = cv.getContext('2d'); g.setTransform(r, 0, 0, r, 0, 0); g.clearRect(0, 0, w, h);
    const dur = d.el.duration || 0, cur = d.el.currentTime || 0, k = dur ? cur / dur : 0;
    const col = d.i ? '#9b7bff' : '#ff4d79';
    if (dur && d.loop) { g.fillStyle = '#22c55e26'; g.fillRect(d.loop.in / dur * w, 0, Math.max(2, (d.loop.out - d.loop.in) / dur * w), h); }
    if (d.peaks instanceof Float32Array) {
      const n = d.peaks.length;
      for (let px = 0; px < w; px += 2) {
        const v = d.peaks[Math.floor(px / w * n)], bh = Math.max(1, v * (h - 10));
        g.fillStyle = px / w < k ? col : '#3a4050'; g.fillRect(px, (h - bh) / 2, 1.4, bh);
      }
    } else {
      g.fillStyle = '#2b303c'; g.fillRect(0, h / 2 - 1, w, 2);
      g.fillStyle = col; g.fillRect(0, h / 2 - 1, w * k, 2);
      if (d.id) { g.fillStyle = '#8a90a0'; g.font = '12px Segoe UI, system-ui'; g.fillText(d.peaks === 'x' ? 'Forme d’onde indisponible (fichier trop long)' : 'Analyse du morceau…', 10, 18); }
    }
    if (dur) {
      d.hot.forEach((t, n) => {
        if (t === null) return;
        const x = t / dur * w;
        g.fillStyle = HOT_COL[n]; g.fillRect(x, 0, 2, h);
        g.fillRect(x, 0, 12, 12); g.fillStyle = '#0b0c10'; g.font = 'bold 9px Segoe UI, system-ui'; g.fillText(n + 1, x + 3.5, 9.5);
      });
      g.fillStyle = '#fbbf24'; g.fillRect(d.cue / dur * w, h - 10, 2, 10);
      g.fillStyle = '#fff'; g.fillRect(k * w - 1, 0, 2, h);
    }
    d.root.querySelector('.dk-cur').textContent = fmtT(cur);
    d.root.querySelector('.dk-rem').textContent = '-' + fmtT(Math.max(0, dur - cur));
    const beats = d.root.querySelectorAll('.dk-beats i'), bp = d.bpm && d.id ? djBeatPos(d, cur) : null;
    const nb = bp === null ? -1 : ((Math.floor(bp) % 4) + 4) % 4, flash = bp !== null && bp - Math.floor(bp) < 0.25 && !d.el.paused;
    beats.forEach((b, n) => { b.classList.toggle('on', n === nb); b.classList.toggle('hit', n === nb && flash); });
  });
  requestAnimationFrame(djDraw);
}

/* ---------- SYNC : tempo + temps alignés, puis maintenus (petites corrections de vitesse) ---------- */
// Écart (en secondes réelles) entre le prochain temps de d et celui de l'autre platine o, ramené à ± une demi-période
function djPhaseErr(d, o){
  const pd = 60 / (d.bpm * d.el.playbackRate), po = 60 / (o.bpm * o.el.playbackRate);
  const bd = djBeatPos(d, d.el.currentTime), bo = djBeatPos(o, o.el.currentTime);
  let e = (Math.ceil(bd) - bd) * pd - (Math.ceil(bo) - bo) * po;
  const p = Math.min(pd, po);
  e = ((e % p) + p) % p; if (e > p / 2) e -= p;
  return e;
}
function djSyncOn(d, quiet){
  const o = DJ.d[1 - d.i], say = (m) => { if (!quiet) toast(m, 'err'); };
  if (!d.id || !o.id) { say('Charge un morceau sur les deux platines'); return false; }
  if (!d.bpm || !o.bpm) { say('Tempo pas encore détecté sur les deux platines'); return false; }
  let ratio = o.bpm * o.rate / d.bpm, f = 1;
  [2, 0.5].forEach(m => { if (Math.abs(ratio * m - 1) < Math.abs(ratio - 1)) { ratio *= m; f = m; } });   // demi/double tempo
  if (Math.abs(ratio - 1) > 0.08) { say('Écart de tempo trop grand (plus de 8 %)'); return false; }
  if (o.sync) { o.sync = false; djMeta(o); }   // une seule platine suit l'autre
  d.sync = true; d.syncF = f; d.rate = ratio; d.nudge = 1;
  d.el.playbackRate = d.rate; d.el.defaultPlaybackRate = d.rate;
  djSetTempoUI(d); djAlign(d); djMeta(d);
  return true;
}
function djAlign(d){   // saut immédiat pour aligner les temps (si les deux platines jouent)
  const o = DJ.d[1 - d.i];
  if (!d.sync || d.el.paused || o.el.paused || !d.el.duration) return;
  const e = djPhaseErr(d, o);
  if (Math.abs(e) > 0.004) d.el.currentTime = Math.max(0, d.el.currentTime + e * d.el.playbackRate);
}
setInterval(() => {
  DJ.d.forEach(d => {
    const o = DJ.d[1 - d.i];
    if (!d.sync || !o.id || !o.bpm || d.braking) return;
    // suit le tempo de l'autre platine
    const target = o.bpm * o.rate * d.syncF / d.bpm;
    if (Math.abs(target - d.rate) > 0.0005) { d.rate = target; djSetTempoUI(d); }
    if (d.el.paused || o.el.paused) { if (d.nudge !== 1) { d.nudge = 1; d.el.playbackRate = d.rate; } return; }
    const e = djPhaseErr(d, o);
    if (Math.abs(e) > 0.06) { d.nudge = 1; d.el.playbackRate = d.rate; djAlign(d); return; }
    d.nudge = 1 + Math.max(-0.02, Math.min(0.02, e * 0.6));   // rattrape la dérive en douceur
    d.el.playbackRate = d.rate * d.nudge;
  });
}, 100);

/* ---------- Boucles ---------- */
function djLoop(d, n){
  if (!d.id) return;
  if (d.loop && d.loop.n === n) { d.loop = null; djMeta(d); return; }
  if (!d.bpm) { toast('Tempo pas encore détecté : boucle impossible', 'err'); return; }
  const t = d.el.currentTime, i = Math.floor(djBeatPos(d, t) + 0.02);
  const start = djBeatTime(d, i);
  d.loop = { n, in: start, out: start + n * 60 / d.bpm };
  djMeta(d);
}
setInterval(() => {
  DJ.d.forEach(d => {
    if (!d.loop || d.el.paused) return;
    const t = d.el.currentTime;
    if (t >= d.loop.out - 0.012) d.el.currentTime = d.loop.in + Math.max(0, t - d.loop.out);
    else if (t < d.loop.in - 0.5) d.loop = null;   // déplacé avant la boucle : on en sort
  });
}, 8);

/* ---------- Hot cues ---------- */
function djHot(d, n, erase){
  if (!d.id) return;
  if (erase) { d.hot[n] = null; djCuesSave(d.id, d.hot); djMeta(d); return; }
  if (d.hot[n] === null) {
    d.hot[n] = Math.max(0, djQuant(d, d.el.currentTime));
    djCuesSave(d.id, d.hot); djMeta(d);
    toast(`Repère ${n + 1} placé sur la platine ${d.L}`);
    return;
  }
  d.loop = null;
  d.el.currentTime = d.hot[n];
  if (d.el.paused) { djCtx(); d.el.play().catch(() => {}); }
  djMeta(d);
}

/* ---------- Repère + boucle, sauts de temps, taille de boucle ---------- */
const djBeats = n => n >= 1 ? `${n} temps` : n === 0.5 ? '½ temps' : '¼ temps';
function djCueLoop(d, n, erase){
  if (!d.id) return;
  if (erase) { djHot(d, n, true); return; }
  if (!d.bpm) { toast('Tempo pas encore détecté : boucle impossible', 'err'); return; }
  if (d.loop && d.loop.cue === n) { d.loop = null; djMeta(d); return; }   // re-clic : on sort de la boucle
  if (d.hot[n] === null) { d.hot[n] = Math.max(0, djQuant(d, d.el.currentTime)); djCuesSave(d.id, d.hot); }
  const st = d.hot[n];
  d.loop = { n: d.lsz, in: st, out: st + d.lsz * 60 / d.bpm, cue: n };
  d.el.currentTime = st;
  if (d.el.paused) { djCtx(); d.el.play().catch(() => {}); }
  djMeta(d);
}
function djJump(d, dir, big){
  if (!d.id) return;
  if (!d.bpm) { toast('Tempo pas encore détecté : saut impossible', 'err'); return; }
  const dt = dir * (big ? 16 : 4) * 60 / d.bpm, dur = d.el.duration || 0;
  let t = d.el.currentTime + dt;
  if (t < 0 || (dur && t > dur - 0.2)) { toast(dir < 0 ? 'Début du morceau' : 'Fin du morceau'); return; }
  if (d.loop) { d.loop.in += dt; d.loop.out += dt; if (d.loop.in < 0) { d.loop = null; } else delete d.loop.cue; }   // la boucle se déplace avec la lecture
  d.el.currentTime = t; djMeta(d);
}
function djLoopSize(d, z){
  d.lsz = Math.max(0.25, Math.min(32, d.lsz * z));
  if (d.loop && d.bpm) {
    d.loop.n = d.lsz; d.loop.out = d.loop.in + d.lsz * 60 / d.bpm;
    const t = d.el.currentTime; if (t >= d.loop.out) d.el.currentTime = d.loop.in + (t - d.loop.in) % (d.loop.out - d.loop.in);
  }
  djMeta(d);
}

/* ---------- Enchaînement automatique : le crossfader glisse vers l'autre platine ---------- */
function djStopMix(){
  if (DJ.mix) { clearInterval(DJ.mix.timer); clearTimeout(DJ.mix.wait); const r = DJ.mix.restore; DJ.mix = null; if (r) r(); }
  DJ.d.forEach(d => { if (d.bassCut) { d.bassCut = false; djApply(d); } });
  djMixBtn();
}
function djMixTarget(){   // platine visée : celle qui ne joue pas
  const pa = !DJ.d[0].el.paused, pb = !DJ.d[1].el.paused;
  if (pa && !pb) return 1;
  if (pb && !pa) return 0;
  return DJ.xf <= 0.5 ? 1 : 0;
}
function djMixBtn(){
  const b = $('#automix'); if (!b || DJ.d.length < 2) return;
  b.textContent = DJ.mix ? (DJ.mix.waiting ? 'Départ sur la mesure…' : 'Arrêter l’enchaînement') : (djMixTarget() ? 'Enchaîner vers B ▶' : '◀ Enchaîner vers A');
}
// Les deux tempos sont-ils assez proches pour être calés (y compris moitié / double) ?
function djTempoOk(a, b){
  if (!a.bpm || !b.bpm) return false;
  const r = b.bpm * b.rate / a.bpm;
  return [1, 2, 0.5].some(m => Math.abs(r * m - 1) <= 0.08);
}
DJ.beatmix = LSJ.get('beatmix', true);
function djBeatBtn(){
  const b = $('#beatmix'); if (!b) return;
  b.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4 12h2l2-6 3 12 3-9 2 3h4"/></svg><span>Calé ${DJ.beatmix ? 'oui' : 'non'}</span>`;
  b.classList.toggle('on', DJ.beatmix);
}
/* ---------- Smart Mix : le type d'enchaînement est choisi pour chaque paire de morceaux ----------
   tempo (calable ou non), tonalités (compatibles ou non), énergie (qui monte, qui descend) */
DJ.smart = LSJ.get('smartmix', true);
function djTempoGap(a, b){
  if (!a.bpm || !b.bpm) return null;
  let r = b.bpm / a.bpm; [2, 0.5].forEach(m => { if (Math.abs(r * m - 1) < Math.abs(r - 1)) r *= m; });
  return Math.abs(r - 1) * 100;
}
function djSmartPlan(a, b){
  const gap = djTempoGap(a, b);
  const kOk = a.key && b.key && a.key.cam && b.key.cam ? djKeyOk(a.key, b.key) : null;
  const ea = (djInfo(a.id) || {}).e, eb = (djInfo(b.id) || {}).e, de = ea && eb ? eb - ea : 0;
  const ks = a.key && b.key && a.key.cam && b.key.cam ? `${a.key.cam} → ${b.key.cam}` : '';
  if (gap === null) return { type: 'echo', label: 'Écho de sortie', why: 'tempo pas encore connu', bars: 0 };
  if (gap > 8) return { type: 'echo', label: 'Écho de sortie', why: `tempos trop éloignés pour être calés (${fr1(gap)} %)`, bars: 0 };
  if (de >= 3) return { type: 'drop', label: 'Montée rapide', why: `l’énergie monte (${ea} → ${eb}/10)`, bars: 2, filterOut: true };
  if (kOk === false) return { type: 'short', label: 'Fondu court calé', why: `tonalités éloignées (${ks})`, bars: 4, filterOut: true };
  if (kOk === true && gap <= 4 && Math.abs(de) <= 2) return { type: 'long', label: 'Fondu long calé', why: `tempos proches et tonalités compatibles (${ks})`, bars: 16 };
  if (de <= -3) return { type: 'blend', label: 'Fondu calé en douceur', why: `l’énergie redescend (${ea} → ${eb}/10)`, bars: 16, filterOut: true };
  return { type: 'blend', label: 'Fondu calé', why: kOk === true ? `tonalités compatibles (${ks}), ${fr1(gap)} % d’écart de tempo` : `${fr1(gap)} % d’écart de tempo`, bars: 8 };
}
// Morceau court : l'enchaînement ne prend jamais plus d'un tiers du morceau qui part
function djFitPlan(a, plan){
  if (!plan.bars || !a.bpm || !a.el.duration) return plan;
  const bar = 4 * 60 / a.bpm, max = Math.max(4, (a.el.duration - (a.b0 || 0)) / 3);
  let bars = plan.bars; while (bars > 1 && bars * bar > max) bars /= 2;
  return bars === plan.bars ? plan : Object.assign({}, plan, { bars });
}
// Fin réelle de la musique de A (sans le silence ni la fin du fondu), puis départ de l'enchaînement sur une phrase de 8 mesures
function djMixOutTime(a, plan){
  const dur = a.el.duration || 0; let end = dur;
  if (a.zp && a.zp.all && a.zp.all.length > 400) {
    const all = a.zp.all, fps = a.zp.fps, n = all.length, w = Math.max(10, Math.round(fps));
    const sm = []; for (let i = 0; i < n; i += 7) sm.push(all[i]); sm.sort((x, y) => x - y);
    const thr = (sm[Math.floor(sm.length / 2)] || 0) * 0.35, lim = Math.max(n * 0.5, n - 40 * fps);   // au plus 40 s de fin coupée
    let sum = 0; for (let i = n - w; i < n; i++) sum += all[i];
    let i = n - 1;
    while (i - w > lim && sum / w < thr) { sum += all[i - w] - all[i]; i--; }
    end = Math.min(dur, (i + 1) / fps);
  }
  const beat = a.bpm ? 60 / a.bpm : 0.5;
  const lenS = plan.type === 'echo' ? beat : plan.bars * 4 * beat;
  let at = end - lenS;
  if (a.bpm) {
    const b = (at - a.b0) / beat, phrase = Math.floor(b / 32) * 32, bar = Math.floor(b / 4) * 4;
    at = a.b0 + (b - phrase <= 16 ? phrase : bar) * beat;
  }
  return Math.max(at, Math.min(dur - lenS, (a.el.currentTime || 0) + 2));
}
function djAutoMix(planArg){
  if (DJ.mix) { djStopMix(); return; }
  const to = djMixTarget(), from = 1 - to, dt = DJ.d[to], df = DJ.d[from];
  if (!dt.id) { toast(`Charge d'abord un morceau sur la platine ${dt.L}`, 'err'); return; }
  djCtx(); djPauseMain();
  const fromOn = !!(df.id && !df.el.paused);
  const plan = (planArg && planArg.why) ? planArg : (DJ.smart && fromOn ? djFitPlan(df, djSmartPlan(df, dt)) : null);
  const echo = !!(plan && plan.type === 'echo' && fromOn);
  const calé = (plan ? !echo : DJ.beatmix) && fromOn && dt.bpm && df.bpm && djTempoOk(dt, df);
  if (!plan && DJ.beatmix && fromOn && dt.bpm && df.bpm && !calé) toast('Tempos trop éloignés (plus de 8 %) : enchaînement simple', 'err');
  if (plan && fromOn) toast(`Smart Mix : ${plan.label} (${plan.why})`);
  let ms = (echo ? 2.2 : DJ.len) * 1000, delay = 0, bar = 0;
  if (echo) {
    // Écho de sortie : départ sur le prochain premier temps de mesure de A (si son tempo est connu)
    if (df.bpm) { const rf = df.el.playbackRate || 1, bp = djBeatPos(df, df.el.currentTime); let nb = Math.ceil(bp / 4 - 1e-6) * 4; if ((nb - bp) * 60 / (df.bpm * rf) < 0.08) nb += 4; delay = (nb - bp) * 60 / (df.bpm * rf) * 1000; }
    if (dt.el.paused && dt.el.currentTime < 0.05) dt.el.currentTime = startPoint(dt);
  }
  if (calé) {
    // 1. Même tempo que le morceau en cours
    djSyncOn(dt, true);
    const rf = df.el.playbackRate || 1;
    bar = 4 * 60 / (df.bpm * rf);                                  // durée réelle d'une mesure (4 temps)
    // 2. Durée de l'enchaînement arrondie à un nombre entier de mesures
    ms = (plan ? plan.bars : Math.max(1, Math.round(DJ.len / bar))) * bar * 1000;
    if (plan) {   // jamais plus long que ce qui reste du morceau A
      const left = (df.el.duration - df.el.currentTime) / (df.el.playbackRate || 1);
      while (ms > bar * 1000 && ms / 1000 > left - 0.5) ms /= 2;
    }
    // 3. Départ sur le prochain premier temps de mesure du morceau en cours
    const bp = djBeatPos(df, df.el.currentTime);
    let nextBar = Math.ceil(bp / 4 - 1e-6) * 4;
    if ((nextBar - bp) * 60 / (df.bpm * rf) < 0.08) nextBar += 4;   // trop proche : mesure suivante
    delay = (nextBar - bp) * 60 / (df.bpm * rf) * 1000;
    if (dt.el.paused) {
      // Le morceau entrant part de son repère (ou de son premier temps), calé sur un temps
      const c = dt.el.currentTime;
      dt.el.currentTime = c < 0.05 ? startPoint(dt) : djQuant(dt, c);
      dt.bassCut = true; djApply(dt);
    }
  }
  const filt0 = df.filt, echo0 = df.echo;
  const restore = () => { if (df.filt !== filt0 || df.echo !== echo0) { df.filt = filt0; df.echo = echo0; djApply(df); } };
  if (echo) {
    const run = () => {
      if (!DJ.mix) return;
      DJ.mix.waiting = false;
      const beat = df.bpm ? 60 / (df.bpm * (df.el.playbackRate || 1)) : 0.5;
      df.echo = 0.85; djApply(df);   // l'écho se lance sur le temps…
      DJ.mix.wait = setTimeout(() => {
        if (!DJ.mix) return;
        df.el.pause();                // …le morceau A s'arrête, seul son écho continue
        if (dt.el.paused) dt.el.play().catch(() => {});
        // B entre vite (courbe rapide au début), la traîne d'écho de A s'éteint en même temps
        const x0 = DJ.xf, x1 = to ? 1 : 0, t0 = performance.now();
        DJ.mix.timer = setInterval(() => {
          const k = Math.min(1, (performance.now() - t0) / ms), e = 1 - Math.pow(1 - k, 3);
          DJ.xf = x0 + (x1 - x0) * e; $('#xf').value = Math.round(DJ.xf * 1000); djApplyXf();
          if (k >= 1) djStopMix();
        }, 25);
        djMixBtn();
      }, beat * 1000);
    };
    DJ.mix = { waiting: delay > 0, timer: null, wait: delay > 0 ? setTimeout(run, delay - 30) : null, calé: false, ms, bar, plan, restore };
    if (!delay) run(); else djMixBtn();
    return;
  }
  const run = () => {
    if (!DJ.mix) return;
    DJ.mix.waiting = false;
    if (dt.el.paused) dt.el.play().catch(() => {});
    if (calé) { dt.bassCut = true; djApply(dt); requestAnimationFrame(() => djAlign(dt)); }
    const x0 = DJ.xf, x1 = to ? 1 : 0, t0 = performance.now();
    let swapped = !calé;
    DJ.mix.timer = setInterval(() => {
      const k = Math.min(1, (performance.now() - t0) / ms);
      DJ.xf = x0 + (x1 - x0) * k; $('#xf').value = Math.round(DJ.xf * 1000); djApplyXf();
      // 4. Échange des basses à mi-parcours (sur une mesure) : jamais deux grosses caisses en même temps
      if (!swapped && k >= 0.5) { swapped = true; dt.bassCut = false; df.bassCut = true; djApply(dt); djApply(df); }
      // Smart Mix : le morceau qui part s'éclaircit (filtre passe-haut) pour laisser la place
      if (plan && plan.filterOut) { const f = Math.round(filt0 + (60 - filt0) * Math.min(1, k * 1.25)); if (f !== df.filt) { df.filt = f; djApply(df); } }
      if (k >= 1) { df.el.pause(); djStopMix(); }
    }, 25);
    djMixBtn();
  };
  DJ.mix = { waiting: delay > 0, timer: null, wait: delay > 0 ? setTimeout(run, delay - 30) : null, calé, ms, bar, plan, restore };
  if (!delay) run(); else djMixBtn();
}

/* ---------- Enregistrement du mix (sortie salle) en MP3 ---------- */
function djRecBtn(){
  const b = $('#recbtn'); if (!b) return;
  if (DJ.rec) {
    const s = Math.floor((performance.now() - DJ.rec.t0) / 1000);
    b.innerHTML = `${IC.rec}<span>${fmtT(s)}</span>`; b.classList.add('on'); b.title = 'Arrêter et enregistrer le mix en MP3';
  } else { b.innerHTML = `${IC.rec}<span>Enregistrer</span>`; b.classList.remove('on'); b.title = 'Enregistrer ton mix (sortie salle) en MP3'; }
}
function djRecToggle(){
  if (DJ.rec) { DJ.rec.mr.stop(); return; }
  if (!window.MediaRecorder) { toast('Enregistrement non pris en charge', 'err'); return; }
  djCtx();
  const dest = DJ.ctx.createMediaStreamDestination(); DJ.limOut.connect(dest);
  const type = ['audio/webm;codecs=opus', 'audio/webm', 'audio/ogg;codecs=opus'].find(t => MediaRecorder.isTypeSupported(t)) || '';
  const mr = new MediaRecorder(dest.stream, type ? { mimeType: type, audioBitsPerSecond: 256000 } : {});
  const chunks = [];
  mr.ondataavailable = e => { if (e.data && e.data.size) chunks.push(e.data); };
  mr.onstop = async () => {
    clearInterval(DJ.rec.timer); try { DJ.limOut.disconnect(dest); } catch {}
    const secs = (performance.now() - DJ.rec.t0) / 1000; DJ.rec = null; djRecBtn();
    if (secs < 2) { toast('Enregistrement trop court, ignoré'); return; }
    const blob = new Blob(chunks, { type: type || 'audio/webm' });
    toast('Mix enregistré, conversion en MP3…');
    try {
      const r = await fetch('/api/recording', { method: 'POST', headers: { 'Content-Type': 'application/octet-stream' }, body: blob });
      if (!r.ok) throw new Error();
    } catch { toast('Impossible d’enregistrer le mix', 'err'); }
  };
  mr.start(1000);
  DJ.rec = { mr, t0: performance.now(), timer: setInterval(djRecBtn, 500) };
  { const s = tlSession(true); s.rec = Date.now(); tlPut(s); }   // la tracklist pourra se caler sur le fichier enregistré
  djRecBtn();
  toast('Enregistrement du mix démarré');
}

/* ---------- Création des deux platines et de leurs commandes ---------- */
['A', 'B'].forEach((L, i) => {
  const root = $('#deck' + L); root.innerHTML = djDeckHtml(L);
  const el = new Audio(); el.preload = 'auto';
  const sv = { voix: new Audio(), instru: new Audio() }; sv.voix.preload = sv.instru.preload = 'auto';
  const d = { i, L, root, el, sv, hasStems: false, id: null, stem: 'orig', cue: 0, bpm: null, b0: 0, peaks: null, rate: 1, nudge: 1, vol: 1,
              eq: { low: 0, mid: 0, high: 0 }, filt: 0, echo: 0, rev: 0, key: null, pfl: false, sync: false, syncF: 1, loop: null, lsz: 4, hot: [null, null, null, null], nodes: null };
  DJ.d.push(d);
  const q = s => root.querySelector(s);
  root.querySelectorAll('.dk-stem button').forEach(b => { b.disabled = b.dataset.s !== 'orig'; b.classList.toggle('on', b.dataset.s === 'orig'); });
  djPlayIcon(d);
  el.addEventListener('play', () => { djPlayIcon(d); djPauseMain(); });
  el.addEventListener('playing', () => { DJ.autoPending = false; djAlign(d); });
  el.addEventListener('pause', () => { djPlayIcon(d); djStemFollow(d); });
  el.addEventListener('play', () => djStemFollow(d, true));
  el.addEventListener('seeking', () => djStemFollow(d, true));
  el.addEventListener('ratechange', () => { if (d.hasStems) ['voix', 'instru'].forEach(k => { d.sv[k].preservesPitch = el.preservesPitch; d.sv[k].playbackRate = el.playbackRate; }); });
  el.addEventListener('ended', () => djPlayIcon(d));
  d.toggle = () => {
    if (!d.id) { toast(`Charge un morceau sur la platine ${L}`, 'err'); return; }
    djCtx();
    if (el.paused) el.play().catch(() => {}); else el.pause();
  };
  d.cueBtn = () => {
    if (!d.id) return;
    if (!el.paused) { el.pause(); el.currentTime = d.cue; } else { d.cue = djQuant(d, el.currentTime); el.currentTime = d.cue; }
  };
  d.syncBtn = () => { if (d.sync) { d.sync = false; d.nudge = 1; el.playbackRate = d.rate; djMeta(d); } else if (djSyncOn(d)) toast(`Platine ${L} synchronisée`); };
  q('.dk-play').onclick = d.toggle;
  // Fader de pitch : vers le bas = plus rapide, comme sur une platine
  const slot = q('.tt-slot'), tIn = q('.dk-tempo');
  const pitchAt = e => { const r = slot.getBoundingClientRect(); let v = ((e.clientY - r.top) / r.height - 0.5) / 0.44 * 8; v = Math.round(Math.max(-8, Math.min(8, v)) * 10) / 10; tIn.value = v; tIn.dispatchEvent(new Event('input', { bubbles: true })); };
  slot.addEventListener('pointerdown', e => { slot.setPointerCapture(e.pointerId); pitchAt(e); slot.onpointermove = pitchAt; });
  slot.addEventListener('pointerup', () => { slot.onpointermove = null; });
  slot.addEventListener('dblclick', () => { tIn.value = 0; tIn.dispatchEvent(new Event('input', { bubbles: true })); });
  // Disque à la main : tourner le vinyle déplace la lecture (la platine reprend à la main relâchée)
  const rec = q('.tt-rec');
  const ang = e => { const r = rec.getBoundingClientRect(); return Math.atan2(e.clientY - (r.top + r.height / 2), e.clientX - (r.left + r.width / 2)) * 180 / Math.PI; };
  rec.addEventListener('pointerdown', e => {
    if (!d.id) return;
    rec.setPointerCapture(e.pointerId);
    djCtx();
    const scr = !!(d.scrNode && d.scrBuf);
    if (!d.scrBuf) djScratchLoad(d);
    d.jog = { a: ang(e), play: !el.paused, start: el.currentTime, turn: 0, scr };
    d.loop = null;
    if (!el.paused) el.pause();
    if (scr) { d.scrPos = el.currentTime; d.scrNode.port.postMessage({ start: el.currentTime, v: d.jog.play ? d.rate : 0 }); }   // la main se pose : le disque s'arrête
  });
  rec.addEventListener('pointermove', e => {
    if (!d.jog) return;
    const a = ang(e); let da = a - d.jog.a; if (da > 180) da -= 360; if (da < -180) da += 360;
    d.jog.a = a; d.jog.turn += da;
    const t = Math.max(0, Math.min((el.duration || 0) - 0.05, d.jog.start + d.jog.turn / 200));   // 1 tour = 1,8 s, comme un 33 tours
    if (d.jog.scr) d.scrNode.port.postMessage({ target: t }); else el.currentTime = t;
  });
  const jogEnd = () => {
    if (!d.jog) return;
    const j = d.jog; d.jog = null;
    if (j.scr) {
      const pos = d.scrPos != null ? d.scrPos : el.currentTime;
      d.scrNode.port.postMessage({ release: true, motor: j.play, rate: d.rate });   // la platine repart toute seule
      el.currentTime = Math.max(0, Math.min((el.duration || 0) - 0.05, pos + (j.play ? 0.15 * d.rate : 0)));
      d.scrPos = null;
    }
    if (j.play) { djCtx(); el.play().catch(() => {}); }
  };
  rec.addEventListener('pointerup', jogEnd); rec.addEventListener('pointercancel', jogEnd);
  q('.dk-cue').onclick = d.cueBtn;
  q('.dk-sync').onclick = d.syncBtn;
  q('.dk-pfl').onclick = () => {
    if (!djOut().cue) {
      toast('Choisis d’abord ta sortie casque dans Paramètres', 'err');
      show('set'); setTimeout(() => $('#djcard').scrollIntoView({ behavior: 'smooth' }), 50); return;
    }
    djCtx(); djApplyOutputs();
    d.pfl = !d.pfl; djApply(d); djMeta(d);
  };
  root.querySelectorAll('.dk-hot').forEach(b => {
    b.onclick = e => djHot(d, +b.dataset.h, e.shiftKey);
    b.oncontextmenu = e => { e.preventDefault(); djHot(d, +b.dataset.h, true); };
  });
  root.querySelectorAll('.dk-loop').forEach(b => { b.onclick = () => djLoop(d, +b.dataset.n); });
  root.querySelectorAll('.dk-cl').forEach(b => { b.onclick = () => djCueLoop(d, +b.dataset.h); b.oncontextmenu = e => { e.preventDefault(); djCueLoop(d, +b.dataset.h, true); }; });
  root.querySelectorAll('.dk-jmp').forEach(b => { b.onclick = e => djJump(d, +b.dataset.j, e.shiftKey); });
  root.querySelectorAll('.dk-lsz').forEach(b => { b.onclick = () => djLoopSize(d, +b.dataset.z); });
  const cv = q('.dk-wave'); let drag = false;
  const seek = e => { if (!el.duration) return; const r = cv.getBoundingClientRect(); d.loop = null; el.currentTime = Math.max(0, Math.min(1, (e.clientX - r.left) / r.width)) * el.duration; };
  cv.addEventListener('pointerdown', e => { drag = true; cv.setPointerCapture(e.pointerId); seek(e); });
  cv.addEventListener('pointermove', e => { if (drag) seek(e); });
  cv.addEventListener('pointerup', () => { drag = false; djAlign(d); djMeta(d); });
  q('.dk-stem').onclick = e => {
    const b = e.target.closest('button'); if (!b || b.disabled || !d.id || b.dataset.s === d.stem) return;
    d.stem = b.dataset.s; d.peaks = null;
    if (d.hasStems) djStemGains(d); else djSetSrc(d, el.currentTime, !el.paused);   // morceau séparé : bascule instantanée
    djMeta(d); djPrepare(d);
  };
  const tempo = q('.dk-tempo');
  const setTempo = v => {   // réglage manuel : désactive SYNC
    if (d.sync) { d.sync = false; djMeta(d); }
    d.rate = 1 + v / 100; d.nudge = 1; el.playbackRate = d.rate; el.defaultPlaybackRate = d.rate;
    djSetTempoUI(d);
  };
  tempo.oninput = () => setTempo(+tempo.value);
  tempo.ondblclick = () => setTempo(0);
  root.querySelectorAll('.dk-eq').forEach(r => {
    const b = r.dataset.b, out = q(`output[data-o="${b}"]`);
    const set = v => { r.value = v; d.eq[b] = +v; out.textContent = +v <= -26 ? 'coupé' : `${v > 0 ? '+' : ''}${(+v).toFixed(1).replace('.0', '').replace('.', ',')} dB`; djApply(d); };
    r.oninput = () => set(r.value); r.ondblclick = () => set(0);
  });
  const filt = q('.dk-filt'), fout = q('output[data-o="filt"]');
  const setFilt = v => {
    filt.value = v; d.filt = +v; djApply(d);
    const hz = v < 0 ? 20000 * Math.pow(200 / 20000, -v / 100) : 20 * Math.pow(5000 / 20, v / 100);
    fout.textContent = +v === 0 ? '—' : `${v < 0 ? 'PB' : 'PH'} ${hz >= 1000 ? fr1(hz / 1000) + ' k' : Math.round(hz) + ' '}Hz`;
  };
  filt.oninput = () => setFilt(+filt.value); filt.ondblclick = () => setFilt(0);
  root.querySelectorAll('.dk-fx').forEach(r => {
    const k = r.dataset.fx, out = q(`output[data-o="${k}"]`);
    const set = v => { r.value = v; d[k] = v / 100; out.textContent = +v ? v + ' %' : '—'; djApply(d); };
    r.oninput = () => set(+r.value); r.ondblclick = () => set(0);
  });
  const vol = q('.dk-vol');
  vol.oninput = () => { d.vol = vol.value / 100; q('output[data-o="vol"]').textContent = vol.value + ' %'; djApply(d); };
  // Table de mix : boutons rotatifs et fader de volume
  root.querySelectorAll('.knob').forEach(djKnobInit);
  djFaderInit(q('.vf-slot'), vol);
  // Pages de pads
  q('.dk-pmode').onclick = e => {
    const b = e.target.closest('button'); if (!b) return;
    d.pmode = b.dataset.m;
    q('.dk-pmode').querySelectorAll('button').forEach(x => x.classList.toggle('on', x === b));
    root.querySelectorAll('.dk-pads').forEach(p => p.classList.toggle('hid', p.dataset.page !== d.pmode));
    if (d.pmode === 'smp') djSmpRender();
  };
  // Pads d'effets : actifs tant qu'on appuie (le frein se déclenche d'un appui)
  root.querySelectorAll('.pad[data-fx]').forEach(b => {
    const k = b.dataset.fx;
    b.addEventListener('pointerdown', e => { e.preventDefault(); b.setPointerCapture(e.pointerId); djFxOn(d, k); b.classList.add('on'); });
    const off = () => { if (!b.classList.contains('on')) return; b.classList.remove('on'); djFxOff(d, k); };
    b.addEventListener('pointerup', off); b.addEventListener('pointercancel', off); b.addEventListener('lostpointercapture', off);
  });
  q('.dk-pads[data-page="smp"]').addEventListener('pointerdown', e => { const b = e.target.closest('[data-smp]'); if (b && e.button === 0) { e.preventDefault(); djSmp(b.dataset.smp, d.i); } });
});
$('#xf').oninput = e => { djStopMix(); DJ.xf = e.target.value / 1000; djApplyXf(); djMixBtn(); };
$('#xf').ondblclick = () => { djStopMix(); DJ.xf = 0.5; $('#xf').value = 500; djApplyXf(); djMixBtn(); };
$('#automix').onclick = () => djAutoMix();
function djSmartBtn(){
  const b = $('#smartbtn'); if (!b) return;
  b.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z"/><path d="M19 15l.8 2.2L22 18l-2.2.8L19 21l-.8-2.2L16 18l2.2-.8z"/></svg><span>Smart Mix${DJ.smart ? '' : ' non'}</span>`;
  b.classList.toggle('on', DJ.smart);
  ['#mixlen', '#beatmix'].forEach(q => { const e = $(q); if (e) { e.classList.toggle('smartoff', DJ.smart); e.title = DJ.smart ? 'Réglé tout seul par Smart Mix (désactive Smart Mix pour choisir toi-même)' : (q === '#mixlen' ? 'Durée de l\'enchaînement' : 'Enchaînement calé : même tempo, départ sur la mesure, échange des basses'); } });
}
$('#smartbtn').onclick = () => { DJ.smart = !DJ.smart; LSJ.set('smartmix', DJ.smart); djSmartBtn(); cpmKey = ''; toast(DJ.smart ? 'Smart Mix activé : chaque enchaînement est choisi selon le tempo, la tonalité et l’énergie' : 'Smart Mix désactivé : durée et calage réglés à la main'); };
djSmartBtn();
$('#beatmix').onclick = () => { DJ.beatmix = !DJ.beatmix; LSJ.set('beatmix', DJ.beatmix); djBeatBtn(); toast(DJ.beatmix ? 'Enchaînement calé sur le rythme activé' : 'Enchaînement simple (fondu sans calage)'); };
djBeatBtn();
$('#recbtn').onclick = djRecToggle;
$('#limbtn').onclick = () => { DJ.limOn = !DJ.limOn; LSJ.set('djlim', DJ.limOn); djLimApply(); toast(DJ.limOn ? 'Limiteur activé : plus de saturation' : 'Limiteur désactivé'); };
djLimApply();
$('#keysbtn').innerHTML = IC.keys + '<span>Raccourcis</span>';
$('#keysbtn').onclick = () => $('#keyhelp').classList.toggle('show');
$('#keyhelp').onclick = e => { if (e.target === $('#keyhelp') || e.target.closest('.kclose')) $('#keyhelp').classList.remove('show'); };
DJ.len = LSJ.get('mixlen', 8);
const djLen = () => document.querySelectorAll('#mixlen button').forEach(b => b.classList.toggle('on', +b.dataset.l === DJ.len));
$('#mixlen').onclick = e => { const b = e.target.closest('button'); if (!b) return; DJ.len = +b.dataset.l; LSJ.set('mixlen', DJ.len); djLen(); };
djLen(); djMixBtn(); djRecBtn(); requestAnimationFrame(djDraw);

/* ---------- Raccourcis clavier de l'onglet Mix ----------
   Platine A : A lecture · Z CUE · E SYNC · 1 2 3 4 hot cues     Platine B : P lecture · O CUE · I SYNC · 7 8 9 0 hot cues
   Espace : enchaîner · ← → : crossfader · Maj + chiffre : effacer un hot cue */
document.addEventListener('keydown', e => {
  if ($('#v-dj').hidden || e.ctrlKey || e.altKey || e.metaKey || e.target.matches('input:not([type=range]), textarea, select')) return;
  const k = e.key.toLowerCase(), [A_, B_] = DJ.d;
  const map = { a: A_.toggle, z: A_.cueBtn, e: A_.syncBtn, p: B_.toggle, o: B_.cueBtn, i: B_.syncBtn };
  const hot = { Digit1: [0, 0], Digit2: [0, 1], Digit3: [0, 2], Digit4: [0, 3], Digit7: [1, 0], Digit8: [1, 1], Digit9: [1, 2], Digit0: [1, 3] }[e.code];
  if (map[k]) { e.preventDefault(); map[k](); }
  else if (hot) { e.preventDefault(); djHot(DJ.d[hot[0]], hot[1], e.shiftKey); }
  else if (e.code === 'Space') { e.preventDefault(); djAutoMix(); }
  else if (e.code === 'ArrowLeft' || e.code === 'ArrowRight') {
    e.preventDefault(); djStopMix();
    DJ.xf = Math.max(0, Math.min(1, DJ.xf + (e.code === 'ArrowLeft' ? -0.05 : 0.05)));
    $('#xf').value = Math.round(DJ.xf * 1000); djApplyXf(); djMixBtn();
  }
});

/* ---------- Paramètres : sorties salle et casque ---------- */
async function djListOutputs(){
  const sm = $('#outMain'), sc = $('#outCue'), sp = $('#outPlayer'); if (!sm) return;
  let devs = [];
  try { devs = (await navigator.mediaDevices.enumerateDevices()).filter(x => x.kind === 'audiooutput' && x.deviceId !== 'default' && x.deviceId !== 'communications'); } catch {}
  const o = djOut(), named = devs.some(x => x.label);
  const opts = devs.map((x, n) => `<option value="${esc(x.deviceId)}">${esc(x.label || `Sortie audio ${n + 1}`)}</option>`).join('');
  sm.innerHTML = `<option value="">Sortie par défaut de Windows</option>` + opts;
  sp.innerHTML = sm.innerHTML;
  sp.value = devs.some(x => x.deviceId === o.player) ? o.player : '';
  sc.innerHTML = `<option value="">Aucune (pré-écoute désactivée)</option>` + opts;
  sm.value = devs.some(x => x.deviceId === o.main) ? o.main : '';
  sc.value = devs.some(x => x.deviceId === o.cue) ? o.cue : '';
  $('#outNames').hidden = named || !devs.length;
  $('#outHint').textContent = !devs.length ? 'Aucune sortie audio détectée.' : named ? '' : 'Clique sur « Afficher les noms » pour reconnaître tes appareils.';
}
const djSaveOut = () => { LSJ.set('djout', { main: $('#outMain').value, cue: $('#outCue').value, player: $('#outPlayer').value }); djApplyOutputs(); applyPlayerOut(); toast('Sorties audio enregistrées'); };
$('#outPlayer').onchange = djSaveOut;
applyPlayerOut();
$('#outMain').onchange = djSaveOut;
$('#outCue').onchange = () => { djSaveOut(); if (!$('#outCue').value) DJ.d.forEach(d => { d.pfl = false; djApply(d); djMeta(d); }); };
$('#outNames').onclick = async () => {
  try { const s = await navigator.mediaDevices.getUserMedia({ audio: true }); s.getTracks().forEach(t => t.stop()); }
  catch { toast('Autorisation refusée : les sorties restent sans nom', 'err'); }
  djListOutputs();
};
try { navigator.mediaDevices.addEventListener('devicechange', djListOutputs); } catch {}
djListOutputs();

/* ===================== Liste de soirée + Auto-DJ ===================== */
const SET = { ids: LSJ.get('djset', []), played: new Set(), now: null };
const setSave = () => LSJ.set('djset', SET.ids);
// Toute la bibliothèque du Mix (ou le résultat de la recherche) dans la liste de soirée, dans l'ordre affiché
function setAddAll(){
  const f = ($('#djq').value || '').toLowerCase();
  const ids = (state.history || []).filter(x => x.exists && x.uploader !== 'Mix YT MP3' && x.uploader !== 'Mixtape YT MP3' && (!f || (x.title + ' ' + x.uploader).toLowerCase().includes(f))).map(x => x.id).filter(id => !SET.ids.includes(id));
  if (!ids.length) { toast(SET.ids.length ? 'Tous ces morceaux sont déjà dans la liste' : 'Aucun morceau à ajouter', 'err'); return; }
  SET.ids.push(...ids); setSave(); djRenderSet(); djRenderLib(true);
  toast(`${ids.length} morceau${ids.length > 1 ? 'x' : ''} ajouté${ids.length > 1 ? 's' : ''} à la liste de soirée`, 'ok');
}
function setAdd(id){
  if (SET.ids.includes(id)) { SET.ids = SET.ids.filter(x => x !== id); toast('Retiré de la liste de soirée'); }
  else { SET.ids.push(id); toast('Ajouté à la liste de soirée'); }
  setSave(); djRenderSet(); djRenderLib(true);
}
const setValid = () => { const ok = new Set((state.history || []).filter(x => x.exists).map(x => x.id)); SET.ids = SET.ids.filter(id => ok.has(id)); };

// Morceau suivant : la liste de soirée d'abord, puis le morceau de la bibliothèque le plus compatible (tempo + tonalité)
function autoNextId(curId){
  setValid();
  const i = SET.ids.indexOf(curId);
  const fromSet = i >= 0 ? SET.ids.slice(i + 1).find(id => !SET.played.has(id)) : SET.ids.find(id => !SET.played.has(id) && id !== curId);
  if (fromSet) return fromSet;
  // choix automatique mémorisé, pour ne pas changer d'avis à chaque instant
  if (SET.pick && SET.pick.for === curId && !SET.played.has(SET.pick.id) && byId(SET.pick.id)) return SET.pick.id;
  const c = djNextCands(curId, 1)[0];
  if (!c) return null;
  SET.pick = { for: curId, id: c.id };
  return c.id;
}
// Prochain titre idéal : tempo proche, tonalité compatible, énergie voulue (calmer / garder / monter), pas le même artiste
DJ.eDir = LSJ.get('djedir', 0);
const djNorm = s => String(s || '').toLowerCase().normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/\s*(-\s*topic|vevo|official)\s*$/i, '').trim();
const djJit = t => { let h = 2166136261; for (let i = 0; i < t.length; i++) h = Math.imul(h ^ t.charCodeAt(i), 16777619); return (h >>> 0) / 4294967296; };   // petit hasard stable
function djNextCands(curId, n, skip){
  const cur = djInfo(curId), cx = byId(curId), skp = new Set(skip || []);
  const recent = [...SET.played].slice(-3).map(id => byId(id)).filter(Boolean).map(x => djNorm(x.uploader));
  const cand = (state.history || []).filter(x => x.exists && x.id !== curId && !SET.played.has(x.id) && !skp.has(x.id) && x.uploader !== 'Mix YT MP3' && x.uploader !== 'Mixtape YT MP3');
  const target = cur && cur.e ? Math.max(1, Math.min(10, cur.e + 2 * DJ.eDir)) : null;
  return cand.map(x => {
    const inf = djInfo(x.id) || {}, why = []; let sc = djJit(curId + x.id) * 0.15, gap = null, kOk = null;
    if (cur && cur.bpm && inf.bpm) {
      let r = inf.bpm / cur.bpm; [2, 0.5].forEach(m => { if (Math.abs(r * m - 1) < Math.abs(r - 1)) r *= m; });
      gap = Math.abs(r - 1) * 100; sc += gap <= 8 ? 1 - gap / 8 : -0.6;   // tempo hors de portée du calage : en dernier
      why.push(gap <= 8 ? `${fr1(gap)} % de tempo` : `tempo trop loin (${fr1(gap)} %)`);
    } else if (!inf.bpm) { sc -= 0.3; why.push('pas encore analysé'); }
    if (cur && cur.key && inf.key && cur.key.cam && inf.key.cam) { kOk = djKeyOk(cur.key, inf.key); if (kOk) { sc += 0.8; why.push(`tonalité ${inf.key.cam} ✓`); } else why.push(`tonalité ${inf.key.cam}`); }
    if (target && inf.e) { sc += 0.7 * Math.max(0, 1 - Math.abs(inf.e - target) / 3); why.push(`énergie ${inf.e}${inf.e > cur.e ? ' ↗' : inf.e < cur.e ? ' ↘' : ' ='}`); }
    if (cx && djNorm(x.uploader) && djNorm(x.uploader) === djNorm(cx.uploader)) sc -= 0.5;   // éviter deux fois le même artiste d'affilée
    else if (recent.includes(djNorm(x.uploader))) sc -= 0.2;
    if (SET.ids.includes(x.id)) sc += 0.2;
    return { id: x.id, sc, gap, kOk, e: inf.e || null, why };
  }).sort((a, b) => b.sc - a.sc).slice(0, n);
}
const startPoint = d => d.hot[0] !== null ? d.hot[0] : (d.bpm ? d.b0 : 0);

DJ.auto = false;
function autoBtn(){
  const b = $('#autodj'); if (!b) return;
  // Icône « lecture en boucle » (l'ancienne ressemblait à un chargement bloqué) ; elle s'anime seulement quand l'Auto-DJ tourne
  b.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M17 2l4 4-4 4"/><path d="M3 11V9a4 4 0 0 1 4-4h14"/><path d="M7 22l-4-4 4-4"/><path d="M21 13v2a4 4 0 0 1-4 4H3"/><path d="M10.5 9.5v5l4-2.5z" fill="currentColor" stroke-width="1.2"/></svg><span>${DJ.prep ? 'Préparation…' : 'Auto-DJ' + (DJ.auto ? ' activé' : '')}</span>`;
  b.classList.toggle('prep', !!DJ.prep);
  b.title = DJ.auto ? 'Auto-DJ en marche : clique pour reprendre la main' : 'Lance l’Auto-DJ : la soirée s’enchaîne toute seule';
  b.classList.toggle('on', DJ.auto);
}
/* Préparation de la soirée : avant de lancer l'Auto-DJ, on analyse les morceaux de la liste qui ne le sont pas encore
   (quand ils arrivent sur une platine pendant la soirée, il n'y a alors plus rien de lourd à faire) */
async function djPrepareSet(ids){
  const todo = ids.map(byId).filter(djNeedsAna).map(x => x.id);
  if (!todo.length) return true;
  DJ.prep = { n: 0, total: todo.length, skip: false, cancel: false }; djPrepUi(); autoBtn();
  while (anaBusy) await new Promise(r => setTimeout(r, 150));   // une analyse de fond en cours : on la laisse finir
  anaBusy = true;
  for (const id of todo) {
    if (DJ.prep.skip || DJ.prep.cancel) break;
    await djAnalyseOne(id);
    DJ.prep.n++; djPrepUi(); djRenderLib(true); djRenderSet();
  }
  anaBusy = false;
  const go = !DJ.prep.cancel; DJ.prep = null; djPrepUi(); autoBtn();
  return go;
}
function djPrepUi(){
  const b = $('#setprep'); if (!b) return;
  const p = DJ.prep; b.hidden = !p; if (!p) return;
  b.querySelector('.pt').textContent = `Préparation de la soirée : ${p.n}/${p.total} morceau${p.total > 1 ? 'x' : ''} analysé${p.total > 1 ? 's' : ''}`;
  b.querySelector('.pb i').style.width = (p.total ? p.n / p.total * 100 : 0) + '%';
}
async function autoToggle(){
  if (DJ.prep) return;
  // Lancement alors que rien ne joue : on prépare d'abord la liste (tempo, tonalité, forme d'onde)
  if (!DJ.auto && SET.ids.length && DJ.d.every(x => !x.id || x.el.paused)) { if (!(await djPrepareSet(SET.ids))) { toast('Auto-DJ annulé'); return; } }
  DJ.auto = !DJ.auto; autoBtn();
  if (DJ.auto) { djCtx(); djPauseMain(); toast('Auto-DJ activé : la soirée s’enchaîne toute seule'); autoTick(); }
  else toast('Auto-DJ désactivé : tu reprends la main');
  djRenderSet();
}
function autoTick(){
  if (!DJ.auto || DJ.mix || !state) return;
  const playing = DJ.d.filter(d => !d.el.paused && d.id);
  if (!playing.length) {
    // Morceau en cours mis en pause : on attend (sauf si c'est nous qui sommes en train de le lancer)
    const held = DJ.d.find(x => x.id && x.id === SET.now && !x.el.ended);
    if (held) { if (DJ.autoPending) held.el.play().catch(() => {}); return; }
    // Démarrage : morceau suivant sur la platine A, crossfader côté A
    const d = DJ.d[0];
    const id = d.id && !SET.played.has(d.id) ? d.id : autoNextId(SET.now);
    if (!id) { DJ.auto = false; autoBtn(); toast('Plus de morceau à enchaîner : Auto-DJ arrêté'); return; }
    if (d.id !== id) djLoad(0, id, 'orig', true);
    DJ.xf = 0; $('#xf').value = 0; djApplyXf(); djMixBtn();
    const go = () => { d.el.currentTime = startPoint(d); d.el.play().catch(() => {}); };
    if (d.el.readyState >= 1) go(); else d.el.addEventListener('loadedmetadata', go, { once: true });
    SET.now = id; SET.played.add(id); DJ.autoPending = true; djRenderSet();
    return;
  }
  const cur = playing.length === 1 ? playing[0] : (DJ.xf < 0.5 ? DJ.d[0] : DJ.d[1]), nxt = DJ.d[1 - cur.i];
  if (SET.now !== cur.id) { SET.now = cur.id; SET.played.add(cur.id); djRenderSet(); }
  const nextId = autoNextId(cur.id);
  if (!nextId) return;
  if (nxt.id !== nextId && nxt.el.paused) { djLoad(nxt.i, nextId, 'orig', true); return; }   // préchargement
  // Hors enchaînement : retour progressif au tempo d'origine du morceau en cours
  if (!cur.sync && Math.abs(cur.rate - 1) > 0.001 && cur.el.duration - cur.el.currentTime > 40) {
    cur.rate += Math.sign(1 - cur.rate) * Math.min(0.0005, Math.abs(1 - cur.rate));
    cur.el.playbackRate = cur.rate * cur.nudge; djSetTempoUI(cur);
  }
  const remain = (cur.el.duration - cur.el.currentTime) / (cur.el.playbackRate || 1);
  if (DJ.smart && cur.el.duration && nxt.id === nextId && nxt.el.readyState >= 2) {
    // Smart Mix : type d'enchaînement choisi pour cette paire, départ calé sur une phrase avant la vraie fin du morceau
    const sk = [cur.id, nxt.id, cur.bpm, nxt.bpm, cur.zp ? 1 : 0].join('|');
    if (!DJ.smartAt || DJ.smartAt.key !== sk) { const plan = djFitPlan(cur, djSmartPlan(cur, nxt)); DJ.smartAt = { key: sk, plan, at: djMixOutTime(cur, plan) }; }
    if (cur.el.currentTime >= DJ.smartAt.at - 0.6 * (cur.el.playbackRate || 1) || remain <= 3) {
      nxt.loop = null;
      nxt.el.currentTime = startPoint(nxt);
      djAutoMix(DJ.smartAt.plan);
    }
    return;
  }
  const barS = cur.bpm ? 4 * 60 / (cur.bpm * (cur.el.playbackRate || 1)) : 0;
  const need = (barS ? Math.max(1, Math.round(DJ.len / barS)) * barS + barS : DJ.len) + 1;   // durée + attente d'une mesure
  if (cur.el.duration && remain <= need && nxt.id === nextId && nxt.el.readyState >= 2) {
    nxt.loop = null;
    nxt.el.currentTime = startPoint(nxt);
    djAutoMix();
  }
}
setInterval(() => { try { autoTick(); } catch {} }, 400);
// Fin d'un enchaînement automatique : la platine qui reste devient libre (plus de SYNC)
const _djStopMix = djStopMix;
djStopMix = function(){
  const was = !!DJ.mix; _djStopMix();
  if (was && DJ.auto) DJ.d.forEach(d => { if (d.sync && DJ.d[1 - d.i].el.paused) { d.sync = false; d.nudge = 1; d.el.playbackRate = d.rate; djMeta(d); } });
};

// Affichage de la liste (glisser-déposer pour réordonner)
let setKey = '', dragFrom = null;
function djRenderSet(){
  if (!state || $('#v-dj').hidden) return;
  setValid();
  const info = LSJ.get('djinfo', {}), nextId = SET.now ? autoNextId(SET.now) : null;
  const key = JSON.stringify([SET.ids, SET.now, [...SET.played], nextId, DJ.auto, info]);
  if (key === setKey) return; setKey = key;
  $('#setcount').textContent = SET.ids.length ? `${SET.ids.length} titre${SET.ids.length > 1 ? 's' : ''}` : '';
  const nx = nextId && byId(nextId), cu = SET.now && byId(SET.now);
  $('#setnow').innerHTML = DJ.auto
    ? (cu ? `En cours : <b>${esc(cu.title)}</b>${nx ? ` · ensuite : <b>${esc(nx.title)}</b>` : ''}` : 'Auto-DJ prêt…')
    : 'Active <b>Auto-DJ</b> pour enchaîner la liste toute seule.';
  $('#setlist').innerHTML = SET.ids.length ? SET.ids.map((id, i) => {
    const x = byId(id); if (!x) return '';
    const inf = info[id] || {};
    const cls = id === SET.now ? 'now' : id === nextId ? 'next' : SET.played.has(id) ? 'done' : '';
    return `<div class="setitem ${cls}" draggable="true" data-i="${i}">
      <span class="num">${id === SET.now ? '▶' : i + 1}</span>
      ${thumb(x.vid, '', false, x.thumb)}
      <div class="meta"><div class="t">${esc(x.title)}</div><div class="s">${esc(x.uploader)}${inf.bpm ? ` · ${fr1(inf.bpm)} BPM` : ''}${inf.key && inf.key.cam ? ` · ${inf.key.cam}` : ''}</div></div>
      <button class="ib" data-setrm="${i}" title="Retirer de la liste">${I.x}</button></div>`;
  }).join('') : `<div class="setempty">${(state.history || []).some(x => x.exists) ? `Ajoute des morceaux avec le bouton <b>+</b> au bout de chaque titre, dans la <b>Bibliothèque</b> juste en dessous, ou d’un coup avec <b>Tout ajouter à la liste</b>.` : `Ta bibliothèque est vide : télécharge des morceaux, ou mets tes fichiers dans le dossier MP3 (bouton « Dossier MP3 » en bas à gauche).`}<br>Sans liste, l'Auto-DJ choisit lui-même des morceaux compatibles.</div>`;
}
$('#setlist').addEventListener('click', e => {
  const b = e.target.closest('[data-setrm]'); if (!b) return;
  SET.ids.splice(+b.dataset.setrm, 1); setSave(); djRenderSet(); djRenderLib(true);
});
$('#setlist').addEventListener('dragstart', e => { const it = e.target.closest('.setitem'); if (!it) return; dragFrom = +it.dataset.i; it.classList.add('drag'); e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', 'set'); });
$('#setlist').addEventListener('dragend', e => { const it = e.target.closest('.setitem'); if (it) it.classList.remove('drag'); });
$('#setlist').addEventListener('dragover', e => { const it = e.target.closest('.setitem'); if (dragFrom === null || !it) return; e.preventDefault(); e.stopPropagation(); document.querySelectorAll('.setitem.over').forEach(x => x.classList.remove('over')); it.classList.add('over'); });
$('#setlist').addEventListener('drop', e => {
  const it = e.target.closest('.setitem'); if (dragFrom === null || !it) return;
  e.preventDefault(); e.stopPropagation();
  const to = +it.dataset.i, [m] = SET.ids.splice(dragFrom, 1); SET.ids.splice(to, 0, m);
  dragFrom = null; setSave(); setKey = ''; djRenderSet();
});
$('#setsort').onclick = async () => {
  if (SET.ids.length < 2) return;
  const how = await ask('Trier la liste de soirée', 'Dans quel ordre veux-tu enchaîner les morceaux ?', [
    { label: 'Dans l’ordre', sub: 'Ordre des fichiers : 01, 02, 03…', value: 'nom', icon: '🔢' },
    { label: 'Aléatoire', sub: 'Mélangés au hasard', value: 'hasard', icon: '🔀' },
    { label: 'Alphabétique', sub: 'Par titre, de A à Z', value: 'alpha', icon: '🔤' },
    { label: 'Par tempo', sub: 'Du plus lent au plus rapide : l’énergie monte', value: 'bpm', icon: '🎚️' },
    { label: 'Annuler', value: null }], false, true);
  if (!how) return;
  const cmp = (a, b) => String(a).localeCompare(String(b), 'fr', { numeric: true, sensitivity: 'base' });
  if (how === 'bpm') {
    const info = LSJ.get('djinfo', {});
    SET.ids.sort((a, b) => ((info[a] || {}).bpm || 999) - ((info[b] || {}).bpm || 999));
  } else if (how === 'hasard') {
    for (let i = SET.ids.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [SET.ids[i], SET.ids[j]] = [SET.ids[j], SET.ids[i]]; }
  } else if (how === 'alpha') {
    const t = id => ((byId(id) || {}).title || '').replace(/^\s*\d{1,3}\s*[-.)–]\s*/, '');   // « 03 - Lets Groove » se range à L
    SET.ids.sort((a, b) => cmp(t(a), t(b)));
  } else {
    const nm = id => { const x = byId(id) || {}; return x.file || x.title || ''; };
    SET.ids.sort((a, b) => cmp(nm(a), nm(b)));
  }
  SET.played = new Set(); setSave(); setKey = ''; djRenderSet(); djRenderLib(true);
  toast({ nom: 'Liste remise dans l’ordre des fichiers', hasard: 'Liste mélangée au hasard', alpha: 'Liste triée de A à Z', bpm: 'Liste triée par tempo croissant' }[how], 'ok');
};
$('#setclear').onclick = async () => { if (!SET.ids.length || !(await askYes('Vider la liste de soirée ?', 'Les morceaux restent dans ta bibliothèque.', 'Vider la liste', true))) return; SET.ids = []; SET.played.clear(); setSave(); djRenderSet(); djRenderLib(true); };
$('#autodj').onclick = autoToggle;
$('#setall').onclick = setAddAll;
$('#prepskip').onclick = () => { if (DJ.prep) DJ.prep.skip = true; };
$('#prepcancel').onclick = () => { if (DJ.prep) DJ.prep.cancel = true; };
// Auto-DJ sur un dossier : choisir le dossier → ses morceaux forment la liste de soirée → l'Auto-DJ démarre
$('#autodir').onclick = async () => {
  const b = $('#autodir'); if (b.disabled) return;
  b.disabled = true;
  try {
    const dir = await pickDir('autodj'); if (!dir) return;
    const n0 = (state.fimp || {}).n || 0;
    const r = await api('/api/importdir', { dir }); if (r.error) { toast(r.error, 'err'); return; }
    toast('Lecture du dossier…');
    let f = null;
    for (let i = 0; i < 600; i++) {
      await new Promise(res => setTimeout(res, 500));
      const st = await api('/api/state'); render(st);
      if (st.fimp && st.fimp.n > n0 && st.fimp.status === 'fini') { f = st.fimp; break; }
    }
    if (!f || !f.ids.length) { toast('Aucun morceau lisible dans ce dossier', 'err'); return; }
    let ids = f.ids;
    if (SET.ids.length && !(SET.ids.length === ids.length && SET.ids.every((x, k) => x === ids[k]))) {
      const v = await ask(`Dossier « ${f.name} »`, `Ta liste de soirée contient déjà ${SET.ids.length} titre${SET.ids.length > 1 ? 's' : ''}. Que faire des ${ids.length} morceau${ids.length > 1 ? 'x' : ''} de ce dossier ?`,
        [{ label: 'Annuler', value: null }, { label: 'Ajouter à la suite', value: 'add' }, { label: 'Remplacer la liste', value: 'rep', kind: 'go' }]);
      if (!v) return;
      if (v === 'add') ids = SET.ids.concat(ids.filter(x => !SET.ids.includes(x)));
    }
    SET.ids = ids; SET.played = new Set(); setSave(); djRenderSet(); djRenderLib(true);
    if (!DJ.auto) await autoToggle();
    if (DJ.auto) toast(`Auto-DJ lancé sur « ${f.name} » : ${f.ids.length} morceau${f.ids.length > 1 ? 'x' : ''}`, 'ok');
  } catch (e) { toast(e.message, 'err'); }
  finally { b.disabled = false; }
};
autoBtn();

/* ---------- Tracklist de soirée : ce qui passe vraiment dans la salle ---------- */
var TL = { pend: {}, orig: 'first', view: null };
const tlAll = () => LSJ.get('djlog', []);
function tlSession(create){
  const l = tlAll(), now = Date.now(); let s = l[l.length - 1];
  const last = s ? (s.items.length ? s.items[s.items.length - 1].at : s.start) : 0;
  if (create && (!s || now - last > 3 * 3600e3)) { s = { start: now, items: [] }; l.push(s); LSJ.set('djlog', l.slice(-20)); }   // plus de 3 h sans musique : nouvelle soirée
  return s || null;
}
function tlPut(s){ const l = tlAll(), k = l.findIndex(x => x.start === s.start); if (k >= 0) l[k] = s; else l.push(s); LSJ.set('djlog', l.slice(-20)); tlBtn(); }
function tlAdd(id, at){
  const x = byId(id); if (!x) return;
  const s = tlSession(true), last = s.items[s.items.length - 1];
  if (last && last.id === id && at - last.at < 600e3) return;
  const inf = djInfo(id) || {};
  s.items.push({ at, id, title: x.title, up: x.uploader, bpm: inf.bpm ? Math.round(inf.bpm) : null, cam: inf.key && inf.key.cam || null });
  tlPut(s);
}
function tlBtn(){ const s = tlSession(false), n = s ? s.items.length : 0; $('#tlbtn').textContent = n ? `Tracklist (${n})` : 'Tracklist'; }
setInterval(() => {
  if (!state) return;
  DJ.d.forEach(d => {
    const p = TL.pend[d.i];
    if (!d.id || !djOnAir(d)) return;
    if (!p || p.id !== d.id) { TL.pend[d.i] = { id: d.id, since: Date.now(), acc: 0 }; return; }
    if (p.done) return;
    if (++p.acc >= 20) { p.done = true; tlAdd(d.id, p.since); }   // 20 s dans la salle : le morceau compte
  });
}, 1000);
const tlTime = ms => { const t = Math.max(0, Math.round(ms / 1000)), h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60), ss = String(t % 60).padStart(2, '0'); return h ? `${h}:${String(m).padStart(2, '0')}:${ss}` : `${String(m).padStart(2, '0')}:${ss}`; };
const tlClock = ms => new Date(ms).toLocaleTimeString('fr-FR', { hour: '2-digit', minute: '2-digit' });
const tlDay = ms => new Date(ms).toLocaleDateString('fr-FR', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
function tlText(s, orig){
  if (!s || !s.items.length) return '';
  let items = s.items, t0 = items[0].at;
  if (orig === 'rec' && s.rec) {   // minutage du fichier enregistré : le titre qui jouait au début de l'enregistrement est à 00:00
    const k = items.reduce((a, x, i) => x.at <= s.rec ? i : a, -1);
    items = items.slice(Math.max(0, k)); t0 = s.rec;
  }
  const lines = items.map(x => `${orig === 'clock' ? tlClock(x.at) : tlTime(x.at - t0)}  ${x.title}`);
  return `Soirée du ${tlDay(s.start)} · ${items.length} titre${items.length > 1 ? 's' : ''}\n\n` + lines.join('\n');
}
function tlRender(){
  const l = tlAll().filter(s => s.items.length);
  if (!l.length) { $('#tlsess').innerHTML = '<option>Aucune soirée pour l’instant</option>'; $('#tltxt').textContent = 'Rien encore : lance la musique, chaque morceau qui passe plus de 20 secondes dans la salle apparaîtra ici.'; ['#tlcopy', '#tlsave'].forEach(q => $(q).disabled = true); return; }
  if (!l.some(s => s.start === TL.view)) TL.view = l[l.length - 1].start;
  $('#tlsess').innerHTML = l.slice().reverse().map(s => `<option value="${s.start}">${esc(tlDay(s.start))} · ${tlClock(s.start)} · ${s.items.length} titre${s.items.length > 1 ? 's' : ''}</option>`).join('');
  $('#tlsess').value = String(TL.view);
  const s = l.find(x => x.start === TL.view);
  const rb = $('#tlorig [data-v="rec"]'); rb.disabled = !s.rec; rb.title = s.rec ? `Enregistrement lancé à ${tlClock(s.rec)}` : 'Pas d’enregistrement du mix pendant cette soirée';
  if (TL.orig === 'rec' && !s.rec) TL.orig = 'first';
  $('#tlorig').querySelectorAll('button').forEach(b => b.classList.toggle('on', b.dataset.v === TL.orig));
  $('#tltxt').textContent = tlText(s, TL.orig);
  ['#tlcopy', '#tlsave'].forEach(q => $(q).disabled = false);
}
$('#tlbtn').onclick = () => { TL.view = null; tlRender(); $('#tldlg').classList.add('show'); };
$('#tlclose').onclick = () => $('#tldlg').classList.remove('show');
$('#tlsess').onchange = () => { TL.view = +$('#tlsess').value; tlRender(); };
$('#tlorig').onclick = e => { const b = e.target.closest('button'); if (!b || b.disabled) return; TL.orig = b.dataset.v; tlRender(); };
$('#tlcopy').onclick = async () => {
  const t = $('#tltxt').textContent;
  try { await navigator.clipboard.writeText(t); }
  catch { const a = document.createElement('textarea'); a.value = t; document.body.appendChild(a); a.select(); document.execCommand('copy'); a.remove(); }
  toast('Tracklist copiée', 'ok');
};
$('#tlsave').onclick = () => {
  const s = tlAll().find(x => x.start === TL.view); if (!s) return;
  const d = new Date(s.start), name = `Tracklist ${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}.txt`;
  const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob(['\ufeff' + $('#tltxt').textContent.replace(/\n/g, '\r\n')], { type: 'text/plain;charset=utf-8' }));
  a.download = name; document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 5000);
  toast(`« ${name} » enregistré dans tes Téléchargements`, 'ok');
};
$('#tlnew').onclick = () => {
  const s = tlSession(false); if (!s || !s.items.length) { toast('La soirée en cours est encore vide'); return; }
  const l = tlAll(); l.push({ start: Date.now(), items: [] }); LSJ.set('djlog', l.slice(-20));
  TL.pend = {}; TL.view = null; tlBtn(); tlRender(); toast('Nouvelle soirée : la tracklist repart de zéro');
};
tlBtn();

/* ---------- Analyse de fond : tempo et tonalité de toute la bibliothèque (onglet Mix ouvert) ---------- */
let anaBusy = false;
async function djAnalyseOne(id){
  try {
    const r = await djDecode(url(id, 'orig'));
    if (!r) { const sk = LSJ.get('anaskip', {}); sk[id] = 1; LSJ.set('anaskip', sk); return; }   // fichier trop long : ignoré
    const inf = Object.assign({}, djInfo(id) || {});
    const o = await djWork({ L: new Float32Array(r.mono), R: null, sr: r.sr, need: { rhythm: !inf.bpm, key: !inf.key, energy: !inf.e }, bpm0: inf.bpm || 0, peaks: true });
    await wavePut(id + '|orig', wavePack(o.peaks, o.zp));
    const ni = Object.assign({}, djInfo(id) || {});
    if (o.r) Object.assign(ni, o.r); if (o.key) ni.key = o.key; if (o.en) ni.e = o.en;
    ni.v = 4; djInfoSave(id, ni);
  } catch { const sk = LSJ.get('anaskip', {}); sk[id] = 1; LSJ.set('anaskip', sk); }
}
const djNeedsAna = x => x && x.exists && x.uploader !== 'Mix YT MP3' && x.uploader !== 'Mixtape YT MP3' && !LSJ.get('anaskip', {})[x.id] && !((djInfo(x.id) || {}).v >= 4);
async function djAnalyseLibrary(){
  // Sur tous les écrans, mais jamais pendant une lecture : ni le lecteur, ni les platines du Mix, ni l'Auto-DJ
  if (anaBusy || !state || DJ.prep || !djIdle()) { if (!djIdle() && !DJ.prep) $('#anacount').textContent = ''; return; }
  const todo = (state.history || []).filter(djNeedsAna);
  $('#anacount').textContent = todo.length ? `analyse du tempo, de la tonalité et de l’énergie… (${todo.length} restant${todo.length > 1 ? 's' : ''})` : '';
  if (!todo.length) return;
  anaBusy = true;
  await djAnalyseOne(todo[0].id);
  anaBusy = false;
  djRenderLib(true); djRenderSet(); DJ.d.forEach(djMeta);
}
setInterval(djAnalyseLibrary, 1500);

/* ---------- Bibliothèque de l'onglet Mix ---------- */
let djLibKey = '';
function djRenderLib(force){
  if ($('#v-dj').hidden || !state) return;
  const f = ($('#djq').value || '').toLowerCase(), info = LSJ.get('djinfo', {});
  const rows = (state.history || []).filter(x => x.exists && (!f || (x.title + ' ' + x.uploader).toLowerCase().includes(f)));
  const key = JSON.stringify(rows.map(x => [x.id, x.voix, x.instru])) + f + DJ.d.map(d => d.id).join() + JSON.stringify(info) + SET.ids.join();
  if (!force && key === djLibKey) return; djLibKey = key;
  $('#djlib').innerHTML = rows.length ? rows.map(x => `<div class="item djrow">${thumb(x.vid, x.duration, false, x.thumb)}
      <div class="meta"><div class="t">${esc(x.title)}</div><div class="s">${esc(x.uploader)}${info[x.id] && info[x.id].bpm ? `<span class="tag">${fr1(info[x.id].bpm)} BPM</span>` : ''}${info[x.id] && info[x.id].key && info[x.id].key.cam ? `<span class="tag key" title="${esc(info[x.id].key.name)}">${info[x.id].key.cam}</span>` : ''}${info[x.id] && info[x.id].e ? `<span class="tag nrg" title="Énergie estimée sur 10">⚡${info[x.id].e}</span>` : ''}${x.voix || x.instru ? '<span class="tag">Voix / Instru</span>' : ''}</div></div>
      <div class="acts"><button class="ab plus ${SET.ids.includes(x.id) ? 'on' : ''}" data-setadd="${x.id}" title="${SET.ids.includes(x.id) ? 'Retirer de' : 'Ajouter à'} la liste de soirée">${SET.ids.includes(x.id) ? '✓' : '+'}</button><button class="ab a ${DJ.d[0].id === x.id ? 'on' : ''}" data-load="0" data-id="${x.id}" title="Charger sur la platine A">A</button><button class="ab b ${DJ.d[1].id === x.id ? 'on' : ''}" data-load="1" data-id="${x.id}" title="Charger sur la platine B">B</button></div></div>`).join('')
    : `<div class="empty">${I.note}<div>${f ? 'Aucun résultat' : 'Télécharge des morceaux pour les mixer ici'}</div></div>`;
}
$('#djq').oninput = () => djRenderLib(true);
$('#djlib').onclick = e => {
  const s = e.target.closest('[data-setadd]'); if (s) { setAdd(s.dataset.setadd); return; }
  const b = e.target.closest('[data-load]'); if (b) djLoadSafe(+b.dataset.load, b.dataset.id);
};

/* ---------- Protection : ne jamais couper la platine qui joue par erreur ---------- */
// Une platine « à l'antenne » : en lecture et audible dans la salle (crossfader et volume)
const djOnAir = d => !d.el.paused && d.id && d.vol > 0.02 && (d.i === 0 ? DJ.xf < 0.98 : DJ.xf > 0.02);
function djLoadSafe(i, id){
  const d = DJ.d[i], o = DJ.d[1 - i], x = byId(id);
  if (!x || d.id === id && !d.el.paused) { if (d.id === id) toast(`${x ? x.title : 'Ce morceau'} est déjà sur la platine ${d.L}`); return; }
  if (!djOnAir(d)) { djLoad(i, id); return; }
  const cur = byId(d.id), oFree = !djOnAir(o);
  $('#ldTitle').textContent = `La platine ${d.L} est en train de jouer`;
  $('#ldSub').innerHTML = `« ${esc(cur ? cur.title : '')} » passe en ce moment dans la salle. Charger « ${esc(x.title)} » sur la platine ${d.L} couperait la musique.`
    + (oFree ? '' : `<br><br>La platine ${o.L} joue aussi : attends la fin de l'enchaînement, ou choisis celle à remplacer.`);
  $('#ldBtns').innerHTML = (oFree ? `<button class="go" data-ld="${o.i}">Mettre sur la platine ${o.L}${o.id ? ' (à la place du morceau en attente)' : ''}</button>` : '')
    + `<button class="btn-ghost" data-ld="cancel">Annuler</button>`
    + `<button class="lnk danger" data-ld="${i}" style="align-self:center">Remplacer quand même sur ${d.L} (coupe le son)</button>`;
  $('#loaddlg').dataset.id = id;
  $('#loaddlg').classList.add('show');
  setTimeout(() => { const g = $('#ldBtns .go') || $('#ldBtns .btn-ghost'); g && g.focus(); }, 30);
}
$('#loaddlg').addEventListener('click', e => {
  const b = e.target.closest('[data-ld]'); if (!b && e.target !== $('#loaddlg')) return;
  $('#loaddlg').classList.remove('show');
  if (!b || b.dataset.ld === 'cancel') return;
  djLoad(+b.dataset.ld, $('#loaddlg').dataset.id);
});
// Fenêtre ouverte : les raccourcis du Mix sont suspendus (Échap ferme, Entrée valide le bouton choisi)
document.addEventListener('keydown', e => {
  if (!$('#loaddlg').classList.contains('show')) return;
  if (e.key === 'Escape') $('#loaddlg').classList.remove('show');
  if (e.key !== 'Enter' && e.key !== 'Tab') { e.stopImmediatePropagation(); if (e.key === ' ') e.preventDefault(); }
}, true);

/* --- Onglets --- */
function show(tab){
  document.querySelectorAll('.tabs button').forEach(b => b.classList.toggle('on', b.dataset.tab === tab));
  $('#v-main').hidden = tab !== 'main';
  $('#v-set').hidden = tab !== 'set';
  $('#v-dj').hidden = tab !== 'dj';
  $('#v-mx').hidden = tab !== 'mx';
  document.body.classList.toggle('mx-mode', tab === 'mx');
  if (tab === 'mx') { mxSoundsLoad(); mxKey = ''; mxRender(); }
  document.body.classList.toggle('dj-mode', tab === 'dj');
  document.body.classList.toggle('set-mode', tab === 'set');
  if (tab === 'dj') { djRenderLib(true); setKey = ''; djRenderSet(); if (!djSmpList.length) djSmpLoad(); }
}
document.querySelector('.tabs').onclick = e => { const b = e.target.closest('button'); if (b) show(b.dataset.tab); };

/* --- Paramètres --- */
async function saveSettings(body, okMsg){
  try {
    const s = await api('/api/settings', body);
    if (s.error){ toast(s.error, 'err'); return; }
    render(s); if (okMsg) toast(okMsg, 'ok');
  } catch(e){ toast(e.message, 'err'); }
}
$('#saveDir').onclick = () => saveSettings({outDir: $('#dir').value}, 'Dossier enregistré');
$('#dir').onkeydown = e => { if (e.key === 'Enter') $('#saveDir').click(); };
$('#resetDir').onclick = () => saveSettings({reset: true}, 'Dossier par défaut rétabli');
$('#openDir').onclick = () => api('/api/folder', {});
$('#pick').onclick = async () => {
  const before = state && state.settings.outDir;
  try { const d = await pickDir('out'); if (d && d !== before) toast('Dossier enregistré', 'ok'); }
  catch(e){ toast(e.message, 'err'); }
};
$('#qmode').onclick = e => {
  const b = e.target.closest('button'); if (!b) return;
  saveSettings({quality: b.dataset.m}, b.dataset.m === 'auto' ? 'Qualité automatique activée' : `Qualité fixée à ${b.dataset.m} kbps`);
};
const OPT_LABEL = {trim:'Ne garder que la musique', normalize:'Volume homogène', clean:'Noms et pochettes propres'};
document.querySelectorAll('.opt[data-src]').forEach(o => o.onclick = () => {
  const on = !o.classList.contains('on');
  const list = [...document.querySelectorAll('.opt[data-src]')].filter(x => x === o ? on : x.classList.contains('on')).map(x => x.dataset.src);
  if (!list.length) { toast('Garde au moins une source active', 'err'); return; }
  o.classList.toggle('on', on);
  saveSettings({sources: list}, `${o.querySelector('b').textContent} : ${on ? 'activé' : 'désactivé'}`);
});
document.querySelectorAll('.opt[data-opt]').forEach(o => o.onclick = () => {
  const k = o.dataset.opt, on = !o.classList.contains('on');
  o.classList.toggle('on', on);
  saveSettings({[k]: on}, `${OPT_LABEL[k]} : ${on ? 'activé' : 'désactivé'}`);
});
$('#ck').onclick = e => {
  const b = e.target.closest('button'); if (!b) return;
  saveSettings({cookies: b.dataset.c}, b.dataset.c === 'firefox' ? 'Session Firefox activée' : 'Connexion désactivée');
};

/* --- Actions --- */
$('#folder').onclick = () => api('/api/folder', {});
$('#q').oninput = e => { filter = e.target.value.toLowerCase(); libKey = ''; render(state); };
document.body.addEventListener('click', async e => {
  if (e.target.closest('[data-goto]')) { show('set'); return; }
  const b = e.target.closest('[data-act]'); if (!b) return;
  e.stopPropagation();
  const act = b.dataset.act, id = b.dataset.id;
  // Lecture dans le lecteur intégré
  if (act === 'play') { playFrom(id, 'orig'); return; }
  if (act === 'dzsearch') {
    const it = (state.queue || []).find(x => x.id === id); if (!it || !it.dz) return;
    await search(`${it.dz.artist} ${it.dz.title}`); dzPick = id;
    toast('Choisis la bonne version : elle gardera le nom, l’album et la pochette Deezer');
    window.scrollTo({ top: 0, behavior: 'smooth' }); return;
  }
  if (act === 'playstem') { playFrom(id, b.dataset.stem); return; }
  if (act === 'setup') toast('Mise à jour en cours…');
  if (act === 'separate' && state && state.separation && state.separation.state !== 'pret'){
    show('set'); setTimeout(() => $('#sepcard').scrollIntoView({behavior:'smooth'}), 50);
    toast('Installe d\'abord le module de séparation'); return;
  }
  if (act === 'sepinstall') toast('Installation du module lancée');
  if (act === 'gpuinstall') toast('Téléchargement de la version carte graphique lancé');
  if (act === 'checkupdate') { updKey = ''; }
  if (act === 'delete' && !(await askYes('Envoyer ce MP3 à la corbeille ?', `« ${(byId(id) || {}).title || ''} »\nTu pourras le récupérer dans la corbeille de Windows.`, 'Mettre à la corbeille', true))) return;
  if (act === 'split') {
    const x = byId(id), n = x && x.chapters >= 2 ? `${x.chapters} morceaux` : 'morceaux (selon les chapitres de la vidéo)';
    if (!(await askYes(`Découper « ${x ? x.title : ''} » en ${n} ?`, `Le fichier d'origine reste intact : les morceaux sont créés dans un dossier à part.`, 'Découper'))) return;
  }
  try { const s = await api('/api/' + act, {id, stem: b.dataset.stem}); if (s && s.setup) render(s); }
  catch(err){ toast(err.message, 'err'); }
});

/* --- Rendu --- */
const label = {attente:'En attente', recherche:'Recherche sur YouTube', analyse:'Analyse de la source', telechargement:'Téléchargement', conversion:'Conversion MP3', erreur:'Erreur'};
function render(s){
  if (!s) return;
  state = s;

  // Installation
  const ov = $('#ov');
  if (s.setup === 'installation'){
    ov.classList.add('show');
    $('#ovbox').innerHTML = `<div class="spin"></div><h3>Préparation du premier lancement</h3><p>Installation des outils de conversion (environ 200 Mo, une seule fois).</p><p style="margin-top:10px;color:var(--text)">${s.setupMb ? s.setupMb + ' Mo téléchargés' : 'Démarrage…'}</p>`;
  } else if (s.setup === 'erreur'){
    ov.classList.add('show');
    $('#ovbox').innerHTML = `<h3>Installation impossible</h3><p>${esc(s.setupError || 'Vérifie ta connexion Internet.')}</p><button class="go" data-act="setup">${I.retry}Réessayer</button>`;
  } else if (!updating) ov.classList.remove('show');

  renderUpdate(s);
  maybeOfferUpdate(s);
  if (s.appVersion) renderAbout(s.appVersion);
  renderSepCard(s.separation || {});
  sideRender(s);
  mxState(s.mixtape || {});
  if (s.packImport) packState(s.packImport);
  renderPl(s.playlist || {}); renderFollows(s); renderNews(s.news || []); renderExport(s.export || {});
  renderSearch(s.search);
  djRenderLib(false); djRenderSet();

  // Paramètres
  const st = s.settings || {};
  if (document.activeElement !== $('#dir')) $('#dir').value = st.outDir || '';
  $('#resetDir').hidden = !st.outDir || st.outDir === st.defaultDir;
  document.querySelectorAll('#ck button').forEach(b => b.classList.toggle('on', b.dataset.c === st.cookies));
  document.querySelectorAll('.opt[data-opt]').forEach(o => o.classList.toggle('on', !!st[o.dataset.opt]));
  document.querySelectorAll('.opt[data-src]').forEach(o => o.classList.toggle('on', (st.sources || []).includes(o.dataset.src)));
  document.querySelectorAll('#qmode button').forEach(b => b.classList.toggle('on', b.dataset.m === st.quality));
  $('#qinfo span').textContent = (st.quality === 'auto' ? 'Qualité adaptée à la source' : `Qualité fixée à ${st.quality} kbps`)
    + (st.trim ? ' · musique seule' : '') + (st.normalize ? ' · volume homogène' : '');
  $('#ver').textContent = s.setup === 'maj' ? 'Mise à jour en cours…'
    : `yt-dlp ${s.version || ''} — mis à jour automatiquement à chaque lancement.`;

  // File d'attente
  const q = s.queue || [];
  $('#qsec').hidden = !q.length;
  $('#qcount').textContent = q.length ? q.length : '';
  $('#queue').innerHTML = q.map(it => {
    const id = it.vid || ytId(it.url);
    const err = it.status === 'erreur';
    const pct = it.status === 'telechargement' ? ` · ${String(it.progress).replace('.', ',')} %` : '';
    const hint = err && it.blocked && st.cookies !== 'firefox' ? `<button class="lnk" style="color:var(--a1);margin-left:8px" data-goto="set">Activer la session Firefox</button>` : '';
    const sub = err ? `<span class="st err">${esc(it.error)}</span>${hint}`
              : `${esc(it.uploader || it.url)}${it.dz ? '<span class="tag dz">Deezer</span>' : ''}${qtag(it)}${it.attempt ? `<span class="tag">Tentative ${it.attempt + 1}/${it.tries}</span>` : ''}`;
    const ind = it.status === 'conversion' || it.status === 'analyse' || it.status === 'recherche' || (it.status === 'telechargement' && !it.progress);
    const bar = (it.status === 'telechargement' || it.status === 'conversion' || it.status === 'analyse' || it.status === 'recherche')
      ? `<div class="bar ${ind ? 'ind' : ''}"><i style="width:${it.progress}%"></i></div>` : '';
    const acts = err
      ? `${it.dz ? `<button class="ib" data-act="dzsearch" data-id="${it.id}" title="Choisir moi-même la version sur YouTube">${I.find}</button>` : ''}<button class="ib" data-act="retry" data-id="${it.id}" title="Réessayer">${I.retry}</button><button class="ib" data-act="dismiss" data-id="${it.id}" title="Retirer">${I.x}</button>`
      : `<button class="ib del" data-act="cancel" data-id="${it.id}" title="Annuler">${I.x}</button>`;
    return `<div class="item">${thumb(id, it.duration, false, it.thumb)}<div class="meta"><div class="t">${esc(it.title || (it.status === 'attente' ? 'Dans la file d\'attente' : 'Analyse en cours…'))}</div><div class="s">${sub}</div>${bar}</div>${err ? '' : `<span class="st">${label[it.status]}${pct}</span>`}<div class="acts">${acts}</div></div>`;
  }).join('');

  // Bibliothèque
  const h = s.history || [];
  const total = h.reduce((a, x) => a + (x.exists ? x.size : 0), 0);
  // Durée totale des titres présents sur le disque : « 1 h 24 min », « 42 min », « 3 min 20 s »
  const secs = h.reduce((a, x) => a + (x.exists ? secsOf(x.duration) : 0), 0);
  const fdur = t => { t = Math.round(t); const hh = Math.floor(t / 3600), mm = Math.floor(t % 3600 / 60), ss = t % 60;
    return hh ? `${hh} h ${String(mm).padStart(2, '0')} min` : mm >= 10 ? `${mm} min` : mm ? `${mm} min ${String(ss).padStart(2, '0')} s` : `${ss} s`; };
  $('#stats').textContent = h.length ? `${h.length} titre${h.length > 1 ? 's' : ''} · ${fdur(secs)} · ${mb(total)}` : 'Bibliothèque vide';
  $('#stats').title = h.length ? `Durée totale de la bibliothèque : ${fdur(secs)}` : '';
  $('#hcount').textContent = h.length || '';
  const key = JSON.stringify(h) + filter + '|' + (P.id || '') + (P.playing ? 1 : 0);
  if (key === libKey) return;
  libKey = key;
  const rows = h.filter(x => !filter || (x.title + ' ' + x.uploader).toLowerCase().includes(filter));
  $('#lib').innerHTML = rows.length ? rows.map(x => `
    <div class="item ${x.exists ? '' : 'missing'} ${P.id === x.id ? 'playing' : ''}" ${x.exists ? `data-act="play" data-id="${x.id}" style="cursor:pointer"` : ''}>
      ${thumb(x.vid, x.duration, x.exists, x.thumb).replace('</div>', P.id === x.id ? `</div><div class="eq ${P.playing ? '' : 'paused'}"><i></i><i></i><i></i></div>` : '</div>')}
      <div class="meta"><div class="t">${esc(x.title)}</div>
        <div class="s">${x.uploader ? esc(x.uploader) + '<span class="dot">•</span>' : ''}${x.exists ? mb(x.size) : 'Fichier introuvable'}<span class="dot">•</span>${esc(x.date)}${qtag(x)}${x.splitDir ? '<span class="tag">Découpée</span>' : ''}${x.part ? `<span class="tag">Piste ${x.part}</span>` : ''}</div>${sepHtml(x)}${splitHtml(x)}</div>
      <div class="acts">
        ${canSplit(x) && !x.split ? `<button class="ib" data-act="split" data-id="${x.id}" title="Découper cette mixtape en morceaux (l'original reste intact)">${I.cut}</button>` : ''}
        ${x.exists && !x.sep && !(x.voix && x.instru) ? `<button class="ib" data-act="separate" data-id="${x.id}" title="Séparer voix / instrumental">${I.split}</button>` : ''}
        ${x.exists ? `<button class="ib" data-act="reveal" data-id="${x.id}" title="Afficher dans le dossier">${I.reveal}</button>` : ''}
        <button class="ib del" data-act="${x.exists && !x.outside ? 'delete' : 'forget'}" data-id="${x.id}" title="${x.exists && !x.outside ? 'Supprimer' : x.outside ? 'Retirer de la bibliothèque (le fichier reste dans ton dossier)' : 'Retirer de la liste'}">${x.exists && !x.outside ? I.trash : I.x}</button>
      </div>
    </div>`).join('')
    : `<div class="empty">${I.note}<div>${filter ? 'Aucun résultat' : 'Tes MP3 apparaîtront ici'}</div></div>`;
}

/* --- Playlists YouTube --- */
let plOpen = false, plKey = '';
function renderPl(p){
  const box = $('#plbox2');
  $('#pldlg').classList.toggle('show', plOpen && p.status && p.status !== 'vide');
  if (!plOpen || !p.status || p.status === 'vide') return;
  const k = JSON.stringify(p); if (k === plKey) return; plKey = k;
  if (p.status === 'lecture') { box.innerHTML = `<div class="spin"></div><h3>Lecture de la playlist${p.dz ? ' Deezer' : ''}…</h3><p>YT MP3 récupère la liste des titres.</p><div class="dlg-btns"><button class="btn-ghost" id="plno">Annuler</button></div>`; return; }
  if (p.status === 'erreur' && p.dz) {
    box.innerHTML = `<h3 style="margin-top:0">Lien Deezer illisible</h3><p>${esc(p.error || 'Cette playlist est privée, vide ou introuvable.')}</p><div class="dlg-btns"><button class="btn-ghost" id="plno">Fermer</button></div>`;
    return;
  }
  if (p.status === 'erreur') {
    box.innerHTML = `<h3 style="margin-top:0">Playlist illisible</h3><p>Cette playlist est privée, vide ou introuvable.${p.single ? ' Tu peux quand même télécharger le titre seul.' : ''}</p>
      <div class="dlg-btns"><button class="btn-ghost" id="plno">Fermer</button>${p.single ? '<button class="go" data-pl="one">Ce titre seulement</button>' : ''}</div>`;
    return;
  }
  const canFollow = !p.radio && p.listId;
  const what = p.dzType === 'album' ? 'cet album' : 'cette playlist';
  box.innerHTML = `<div class="dlg-ic">${I.note}</div><h3>${esc(p.title)}</h3>
    <p>${p.count} titre${p.count > 1 ? 's' : ''}${p.radio ? ' · mix généré par YouTube (limité aux 25 premiers)' : ''}${p.dz ? ` · ${p.dzType === 'album' ? 'album' : 'playlist'} Deezer` : ''}</p>
    ${p.dz ? `<p class="dzinfo">Chaque titre est cherché sur YouTube (version album en priorité), puis enregistré avec le nom, l’album et la pochette de Deezer. Les titres déjà dans ta bibliothèque sont ignorés.</p>` : ''}
    <div class="plsample">${(p.sample || []).map(t => `<i>${esc(t)}</i>`).join('')}${p.count > 5 ? `<i>… et ${p.count - 5} autre${p.count - 5 > 1 ? 's' : ''}</i>` : ''}</div>
    ${canFollow ? (p.followed ? `<p style="margin-top:12px;color:var(--ok)">✓ Tu suis déjà cette playlist.</p>` :
      `<label class="chk"><input type="checkbox" id="plfollow"><span>Suivre ${what}<small>(les prochains titres ajoutés${p.dz ? ' sur Deezer' : ''} seront téléchargés tout seuls)</small></span></label>`) : ''}
    <div class="dlg-choice">
      <button class="go" data-pl="all">Télécharger ${p.dzType === 'album' ? 'tout l’album' : 'toute la playlist'} (${p.count})</button>
      ${p.single ? '<button class="btn-ghost" data-pl="one">Ce titre seulement</button>' : ''}
      ${canFollow && !p.followed ? '<button class="btn-ghost" data-pl="follow">Suivre sans télécharger l\'existant</button>' : ''}
      <button class="lnk" id="plno" style="align-self:center;margin-top:4px">Annuler</button>
    </div>`;
}
$('#pldlg').addEventListener('click', async e => {
  if (e.target.closest('#plno')) { plOpen = false; $('#pldlg').classList.remove('show'); try { render(await api('/api/plclose', {})); } catch {} return; }
  const b = e.target.closest('[data-pl]'); if (!b) return;
  const p = state.playlist || {}, f = $('#plfollow');
  const body = b.dataset.pl === 'all' ? { all: true, follow: !!(f && f.checked) } : b.dataset.pl === 'follow' ? { all: false, follow: true } : { all: false, follow: false };
  plOpen = false; $('#pldlg').classList.remove('show');
  try {
    const r = await api('/api/addplaylist', body);
    if (r && r.queue) render(r);
    const n = r && r.added !== undefined ? r.added : p.count;
    toast(body.all ? (n ? `${n} titre${n > 1 ? 's' : ''} ajouté${n > 1 ? 's' : ''} à la file` : 'Tous ces titres sont déjà dans ta bibliothèque') : body.follow ? `Playlist « ${p.title} » suivie` : 'Ajouté à la file');
    if (body.all && body.follow) toast(`Playlist « ${p.title} » suivie`, 'ok');
  } catch(err){ toast(err.message, 'err'); }
});
let fwKey = '';
function renderFollows(s){
  const f = s.follows || [], k = JSON.stringify(f) + s.followBusy; if (k === fwKey) return; fwKey = k;
  $('#plbox').innerHTML = !f.length ? `<p style="margin:12px 0 0;color:var(--muted)">Aucune playlist suivie pour l'instant.</p>` :
    f.map(x => `<div class="fwrow"><div class="ft"><b>${esc(x.title)}${x.dz ? ' <span class="tag dz">Deezer</span>' : ''}</b><span>${x.count} titre${x.count > 1 ? 's' : ''} connus · vérifiée le ${esc(x.last || '—')}</span></div>
      <button class="lnk" data-unfollow="${esc(x.listId)}">Ne plus suivre</button></div>`).join('') +
    `<div class="row" style="margin-top:12px"><button class="btn-ghost" id="fwcheck" ${s.followBusy ? 'disabled' : ''}>${s.followBusy ? 'Vérification…' : 'Vérifier maintenant'}</button></div>`;
}
$('#plbox').addEventListener('click', async e => {
  const u = e.target.closest('[data-unfollow]');
  if (u) { if (!(await askYes('Ne plus suivre cette playlist ?', 'Les titres déjà téléchargés restent dans ta bibliothèque.', 'Ne plus suivre', true))) return; try { render(await api('/api/unfollow', {listId: u.dataset.unfollow})); toast('Playlist retirée'); } catch(err){ toast(err.message, 'err'); } return; }
  if (e.target.closest('#fwcheck')) { try { render(await api('/api/followcheck', {})); toast('Vérification des playlists lancée'); } catch(err){ toast(err.message, 'err'); } }
});
let newsSeen = null;
function renderNews(n){
  const last = n.length ? n[n.length - 1].n : 0;
  if (newsSeen !== null) for (const x of n) if (x.n > newsSeen) toast(x.text, 'ok');
  newsSeen = Math.max(newsSeen || 0, last);
}

/* --- Découpage d'une mixtape (uniquement sur demande) --- */
const secsOf = d => String(d || '').split(':').reduce((a, v) => a * 60 + (+v || 0), 0);
const canSplit = x => x.exists && x.vid && !x.fromMix && !x.splitDir && (x.chapters >= 2 || (x.chapters == null && secsOf(x.duration) >= 600));
function splitHtml(x){
  const sp = x.split;
  if (sp) {
    if (sp.status === 'erreur') return `<div class="sepline err">${esc(sp.error)}<button class="lnk" data-act="splitcancel" data-id="${x.id}">OK</button></div>`;
    const txt = sp.status === 'attente' ? 'Découpage en attente…' : sp.status === 'analyse' ? 'Lecture des chapitres…'
      : sp.status === 'telechargement' ? `Préparation des ${sp.total} morceaux… ${sp.progress} %` : `Morceau ${Math.min(sp.done + 1, sp.total)} sur ${sp.total}`;
    const pct = sp.status === 'decoupe' ? Math.round(sp.done * 100 / sp.total) : sp.status === 'telechargement' ? sp.progress : 0;
    return `<div class="sepline">${txt}<div class="bar ${pct ? '' : 'ind'}"><i style="width:${pct}%"></i></div><button class="lnk" data-act="splitcancel" data-id="${x.id}">Annuler</button></div>`;
  }
  return '';
}

/* --- Export clé USB --- */
let exSel = [];
const exItems = () => (state.history || []).filter(x => x.exists);
function exRender(){
  const items = exItems(), sel = new Set(exSel);
  const ordered = [...exSel.map(id => items.find(x => x.id === id)).filter(Boolean), ...items.filter(x => !sel.has(x.id))];
  $('#exlist').innerHTML = ordered.map(x => `<label><input type="checkbox" data-exid="${x.id}" ${sel.has(x.id) ? 'checked' : ''}><span>${sel.has(x.id) ? `<em>${exSel.indexOf(x.id) + 1}.</em> ` : ''}${esc(x.title)} <em>· ${esc(x.uploader)}</em></span><em>${mb(x.size)}</em></label>`).join('')
    || '<div class="empty" style="padding:20px">Bibliothèque vide</div>';
  const tot = exSel.reduce((a, id) => a + ((items.find(x => x.id === id) || {}).size || 0), 0);
  $('#exsum').textContent = `${exSel.length} titre${exSel.length > 1 ? 's' : ''} sélectionné${exSel.length > 1 ? 's' : ''} · ${mb(tot)}`;
}
$('#usbbtn').innerHTML = I.usb + 'Clé USB';
$('#usbbtn').onclick = () => {
  exSel = []; try { const d = localStorage.getItem('exdir'); if (d) $('#exdir').value = d; } catch {}
  exRender(); renderExport(state.export || {}, true); $('#expdlg').classList.add('show');
};
$('#exlist').addEventListener('change', e => {
  const c = e.target.closest('[data-exid]'); if (!c) return;
  exSel = c.checked ? [...exSel, c.dataset.exid] : exSel.filter(x => x !== c.dataset.exid); exRender();
});
document.querySelector('.expre').addEventListener('click', e => {
  const b = e.target.closest('[data-ex]'); if (!b) return;
  const items = exItems();
  exSel = b.dataset.ex === 'all' ? items.map(x => x.id) : b.dataset.ex === 'set' ? SET.ids.filter(id => items.some(x => x.id === id)) : [];
  if (b.dataset.ex === 'set' && !exSel.length) toast('Ta liste de soirée est vide (onglet Mix)', 'err');
  exRender();
});
$('#expick').onclick = async () => { try { const d = await pickDir('usb'); if (d) $('#exdir').value = d; } catch(err){ toast(err.message, 'err'); } };
$('#exclose').onclick = async () => { $('#expdlg').classList.remove('show'); if (state.export && /fini|erreur/.test(state.export.status)) try { render(await api('/api/exportdone', {})); } catch {} };
$('#exgo').onclick = async () => {
  const dest = $('#exdir').value.trim().replace(/^"|"$/g, '');
  if (!exSel.length) return toast('Coche au moins un titre', 'err');
  if (!dest) return toast('Choisis la clé USB ou le dossier de destination', 'err');
  try { localStorage.setItem('exdir', dest); } catch {}
  try { const r = await api('/api/export', { ids: exSel, dest, numbered: $('#exnum').checked, ascii: $('#exascii').checked }); if (r.error) toast(r.error, 'err'); else render(r); }
  catch(err){ toast(err.message, 'err'); }
};
function renderExport(x, force){
  const st = x.status || 'vide', busy = st === 'copie';
  $('#exgo').disabled = busy; $('#exgo').textContent = busy ? 'Copie en cours…' : 'Copier';
  $('#exprog').innerHTML = st === 'vide' ? '' : st === 'copie'
    ? `<div class="sepline" style="margin-top:14px">Copie ${x.done} / ${x.total}<div class="bar"><i style="width:${Math.round(x.done * 100 / Math.max(1, x.total))}%"></i></div></div>`
    : st === 'fini' ? `<p style="margin-top:14px;color:var(--ok)">✓ ${x.total} titre${x.total > 1 ? 's copiés' : ' copié'}. Tu peux retirer la clé en toute sécurité depuis la barre des tâches.</p>`
    : `<p style="margin-top:14px;color:var(--err)">${esc(x.error)}</p>`;
}


/* ===================== Mode Mixtape ===================== */
const MXDEF = { order: 'tempo', len: 16, dur: 'full', style: 'auto', fx: 'auto', fxVol: -6, title: '', intro: 'u:Dancehall DJ Sound Effects/Sound De Big Ting.wav' };
const MX = Object.assign({ items: [], tr: {} }, LSJ.get('mxproj', {}));
MX.opts = Object.assign({}, MXDEF, MX.opts || {});
const mxSave = () => LSJ.set('mxproj', { items: MX.items, opts: MX.opts, tr: MX.tr });
const MXI = () => LSJ.get('mxinfo', {});
const mxInfoSave = (id, v) => { const c = MXI(); c[id] = v; LSJ.set('mxinfo', c); };
const mxUrl = it => it.kind === 'h' ? url(it.id, 'orig') : `/mxmedia/${it.id}`;
const mxName = it => { if (it.kind === 'h') { const x = byId(it.id); return x ? { t: x.title, a: x.uploader } : { t: '(retiré de la bibliothèque)', a: '' }; } return { t: it.title, a: it.artist }; };
const mxOk = it => { const i = MXI()[it.id]; return i && i.v === 1 && !i.bad; };
let mxSounds = [], mxKey = '', mxBusy = false, mxPrev = null;
const mxAudio = new Audio(); mxAudio.preload = 'auto';
const PLAY_IC = '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M7 4v16l13-8z"/></svg>';
const STOP_IC = '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="6" width="12" height="12" rx="1.5"/></svg>';

// Les fichiers de dossiers sont réenregistrés auprès du moteur à chaque lancement (identifiant stable)
(async () => {
  const paths = MX.items.filter(it => it.kind === 'm').map(it => it.path);
  if (!paths.length) return;
  try {
    const r = await api('/api/mxscan', { paths });
    const byPath = Object.fromEntries((r.files || []).map(f => [f.path, f]));
    MX.items = MX.items.filter(it => it.kind !== 'm' || byPath[it.path]).map(it => it.kind === 'm' ? Object.assign(it, { id: byPath[it.path].id }) : it);
    mxSave(); mxKey = ''; mxRender();
  } catch {}
})();

/* --- Grille des temps précise sur tout le morceau (indispensable pour caler un rendu sans correction en direct) --- */
function mxGrid(x, sr, bpm){
  const hop = 32, n = Math.floor(x.length / hop); if (n < 2000) return null;
  const w = 2 * Math.PI * 150 / sr, al = Math.sin(w) / (2 * 0.707), c = Math.cos(w), a0 = 1 + al;
  const B0 = (1 - c) / 2 / a0, B1 = (1 - c) / a0, A1 = -2 * c / a0, A2 = (1 - al) / a0;
  let x1 = 0, x2 = 0, y1 = 0, y2 = 0;
  const eL = new Float32Array(n), eF = new Float32Array(n);
  for (let f = 0; f < n; f++) {
    let sl = 0, sf = 0;
    for (let k = f * hop, e = k + hop; k < e; k++) { const v = x[k], y = B0 * v + B1 * x1 + B0 * x2 - A1 * y1 - A2 * y2; x2 = x1; x1 = v; y2 = y1; y1 = y; sl += y * y; sf += v * v; }
    eL[f] = Math.log1p(sl * 1e4); eF[f] = Math.log1p(sf * 1e4);
  }
  const raw = new Float32Array(n);
  for (let f = 1; f < n; f++) raw[f] = Math.max(0, eL[f] - eL[f - 1]) + 0.5 * Math.max(0, eF[f] - eF[f - 1]);
  const on = new Float32Array(n);   // lissage triangulaire (± 3 trames ≈ ± 9 ms)
  for (let f = 3; f < n - 3; f++) on[f] = raw[f] * 4 + (raw[f - 1] + raw[f + 1]) * 3 + (raw[f - 2] + raw[f + 2]) * 2 + raw[f - 3] + raw[f + 3];
  const fps = sr / hop, P = 60 / bpm * fps, W = Math.round(12 * fps), step = Math.round(5 * fps);
  const at = k => { const i = Math.floor(k), fr = k - i; return on[i] * (1 - fr) + on[i + 1] * fr; };
  const anchors = [];
  for (let st = 0; st + W < n - 2; st += step) {
    let best = -1, bphi = 0, tot = 0, cnt = 0;
    for (let phi = 0; phi < P; phi += 0.5) {
      let sc = 0; for (let k = st + phi; k < st + W; k += P) sc += at(k);
      tot += sc; cnt++; if (sc > best) { best = sc; bphi = phi; }
    }
    const mean = tot / cnt;
    if (mean > 0 && best / mean > 1.35) anchors.push({ t: (st + bphi) / fps, w: best / mean });
  }
  if (anchors.length < 3) return null;
  // Déroulé progressif : chaque repère est rattaché au temps le plus proche de la grille estimée, puis la grille est réajustée
  const p0 = 60 / bpm;
  let ref = anchors.reduce((a, b) => b.w > a.w ? b : a), Bv = ref.t, Pv = p0;
  const pts = [{ n: 0, t: ref.t }];
  const fit = () => {
    if (pts.length < 2) return;
    const mn = pts.reduce((a, q) => a + q.n, 0) / pts.length, mt = pts.reduce((a, q) => a + q.t, 0) / pts.length;
    let num = 0, den = 0; pts.forEach(q => { num += (q.n - mn) * (q.t - mt); den += (q.n - mn) ** 2; });
    if (den > 0) { Pv = num / den; Bv = mt - Pv * mn; }
  };
  const order = anchors.filter(a => a !== ref).sort((a, b) => Math.abs(a.t - ref.t) - Math.abs(b.t - ref.t));
  for (const a of order) {
    const k = Math.round((a.t - Bv) / Pv), r = a.t - (Bv + k * Pv);
    if (Math.abs(r) < 0.03) { pts.push({ n: k, t: a.t }); fit(); }
  }
  if (pts.length < 3 || Math.abs(Pv / p0 - 1) > 0.02) return null;
  // Affinage final sur les attaques (plein spectre, sans lissage large) : la basse « monte » lentement, l'attaque est nette
  const rf = new Float32Array(n), onF = new Float32Array(n);
  for (let f = 1; f < n; f++) rf[f] = Math.max(0, eF[f] - eF[f - 1]);
  for (let f = 1; f < n - 1; f++) onF[f] = 2 * rf[f] + rf[f - 1] + rf[f + 1];
  const atF = k => { const i = Math.floor(k), fr = k - i; return onF[i] * (1 - fr) + onF[i + 1] * fr; };
  const Pf = Pv * fps, D = Math.round(0.035 * fps);
  let bestD = 0, bestS = -1;
  for (let d = -D; d <= D; d += 0.25) {
    let k = (Bv * fps + d) % Pf; if (k < 0) k += Pf;
    let sc = 0; for (; k < n - 2; k += Pf) sc += atF(k);
    if (sc > bestS) { bestS = sc; bestD = d; }
  }
  Bv += bestD / fps;
  return { bpm: 60 / Pv, b0: ((Bv % Pv) + Pv) % Pv, pts: pts.length };
}
async function mxAnalyse(){
  if (mxBusy || $('#v-mx').hidden || !state) return;
  const it = MX.items.find(x => { const i = MXI()[x.id]; return !i || i.v !== 1; });
  if (!it) return;
  mxBusy = true;
  let inf = { v: 1, bad: true };
  try {
    const r = await djDecode(mxUrl(it), 160 * 1048576);
    if (r) {
      const { mono, sr } = r, base = djRhythm(mono, sr);
      if (base) {
        const g = mxGrid(mono, sr, base.bpm) || base;
        const dj = djInfo(it.id) || {};
        const key = dj.key || djKey(mono, sr);
        // Volume moyen (dB) et début / fin de la musique (fenêtres de 0,5 s)
        const win = Math.floor(sr / 2), nw = Math.floor(mono.length / win), lv = new Float32Array(nw);
        let all = 0; for (let k = 0; k < nw; k++) { let s2 = 0; for (let j = k * win; j < (k + 1) * win; j++) s2 += mono[j] * mono[j]; lv[k] = s2 / win; all += s2; }
        const rms = 10 * Math.log10(all / Math.max(1, mono.length) + 1e-12), thr = Math.pow(10, (rms - 20) / 10);
        let fi = 0; while (fi < nw && lv[fi] < thr) fi++;
        let la = nw - 1; while (la > 0 && lv[la] < thr) la--;
        inf = { v: 1, bpm: Math.round(g.bpm * 1000) / 1000, b0: Math.round(g.b0 * 10000) / 10000, key, rms: Math.round(rms * 10) / 10, dur: mono.length / sr, first: fi / 2, last: (la + 1) / 2, fine: !!g.pts };
      }
    }
  } catch {}
  mxInfoSave(it.id, inf);
  mxBusy = false;
  if (MX.opts.order !== 'manuel') mxSort();
  mxKey = ''; mxRender();
}
setInterval(() => { mxAnalyse().catch(() => { mxBusy = false; }); }, 600);

/* --- Ordre automatique --- */
const mxFold = b => { while (b < 75) b *= 2; while (b >= 150) b /= 2; return b; };
function mxSort(){
  const inf = MXI(), ok = MX.items.filter(mxOk), rest = MX.items.filter(it => !mxOk(it));
  let out = [];
  if (MX.opts.order === 'tempo') out = ok.slice().sort((a, b) => mxFold(inf[a.id].bpm) - mxFold(inf[b.id].bpm));
  else {
    const pool = ok.slice().sort((a, b) => mxFold(inf[a.id].bpm) - mxFold(inf[b.id].bpm));
    if (pool.length) out.push(pool.shift());
    while (pool.length) {
      const c = inf[out[out.length - 1].id];
      let bi = 0, bs = Infinity;
      pool.forEach((it, i) => {
        const o = inf[it.id], dt = Math.log(mxFold(o.bpm) / mxFold(c.bpm));
        const sc = Math.abs(dt) * 100 + (dt < -0.01 ? 3 : 0) + (c.key && c.key.cam && o.key && o.key.cam ? (djKeyOk(c.key, o.key) ? 0 : 6) : 2);
        if (sc < bs) { bs = sc; bi = i; }
      });
      out.push(pool.splice(bi, 1)[0]);
    }
  }
  MX.items = out.concat(rest); mxSave();
}

/* --- Plan de la mixtape : segments, tempos, placements, effets --- */
const FXLEAD = { sirene: 1.6, montante: 1.5, rewind: 1.2, tonnerre: 0.4 };
function mxSegLen(c, s){   // durée de sortie de la source c.in → s
  let acc = 0;
  for (let k = 0; k < c.segs.length; k++) {
    const a = c.segs[k].s, b = Math.min(k + 1 < c.segs.length ? c.segs[k + 1].s : c.out, s);
    if (b > a) acc += (b - a) / c.segs[k].r;
  }
  return acc;
}
function mxSrcAt(c, rel){   // instant source correspondant à rel secondes de sortie
  let acc = 0;
  for (let k = 0; k < c.segs.length; k++) {
    const a = c.segs[k].s, b = k + 1 < c.segs.length ? c.segs[k + 1].s : c.out, d = (b - a) / c.segs[k].r;
    if (acc + d >= rel) return a + (rel - acc) * c.segs[k].r;
    acc += d;
  }
  return c.out;
}
function mxPlan(){
  const inf = MXI(), its = MX.items.filter(mxOk);
  if (!its.length) return null;
  const L = MX.opts.len, fxv = MX.opts.fxVol;
  const T = its.map(it => {
    const I = inf[it.id], p = 60 / I.bpm, nm = mxName(it);
    const fN = Math.max(0, Math.ceil((I.first - I.b0) / p - 0.05));
    const lN = Math.floor((Math.min(I.last, I.dur - 0.05) - I.b0) / p);
    let eN = fN + Math.floor((lN - fN) / 4) * 4;                          // fin sur une mesure
    if (MX.opts.dur !== 'full') eN = Math.min(eN, fN + Math.max(32, Math.round(+MX.opts.dur / p / 16) * 16));
    return { it, I, p, bpm: I.bpm, s: I.b0 + fN * p, e: I.b0 + eN * p, beats: eN - fN, name: nm };
  }).filter(t => t.beats >= 16);
  if (!T.length) return null;
  const rl = T.map(t => t.I.rms).sort((a, b) => a - b), med = rl[Math.floor(rl.length / 2)];
  // Transitions
  const TR = [];
  for (let i = 0; i < T.length - 1; i++) {
    const a = T[i], b = T[i + 1], q = b.bpm / a.bpm;
    let f = 1; [2, 0.5].forEach(m => { if (Math.abs(Math.log(q * m)) < Math.abs(Math.log(q * f))) f = m; });
    const diff = Math.abs(q * f - 1), ov = MX.tr[a.it.id + '>' + b.it.id] || {};
    let style = ov.style || (MX.opts.style === 'auto' ? (diff <= 0.08 ? 'fade' : 'rewind') : MX.opts.style), forced = false;
    const inA = i > 0 && TR[i - 1].style === 'fade' ? L / TR[i - 1].f : 0;
    if (style === 'fade' && (diff > 0.1 || a.beats - inA - L < 24 || b.beats < L / f + 24)) { style = 'rewind'; forced = true; }
    const M = Math.sqrt(a.bpm * b.bpm * f);
    TR.push({ i, style, forced, f, diff, M, rOut: M / a.bpm, rIn: M / (b.bpm * f), fx: ov.fx === undefined ? 'auto' : ov.fx, fromBpm: a.bpm, toBpm: b.bpm });
  }
  // Tempo de chaque morceau : il entre au tempo commun avec le précédent, puis rejoint au milieu (sur une phrase,
  // là où il joue seul) le tempo commun avec le suivant. 1 ou 2 changements seulement : chaque changement de
  // vitesse décale légèrement le son, trop de petits paliers finiraient par décaler les temps.
  T.forEach((t, i) => {
    const tin = TR[i - 1], tout = TR[i];
    const rIn = tin && tin.style === 'fade' ? tin.rIn : 1, rOut = tout && tout.style === 'fade' ? tout.rOut : 1;
    const inEnd = tin && tin.style === 'fade' ? t.s + (L / tin.f) * t.p : t.s;
    const outStart = tout && tout.style === 'fade' ? t.e - L * t.p : t.e;
    const ev = [{ s: t.s, r: rIn }];
    if (Math.abs(rOut - rIn) > 1e-4) {
      const steps = Math.abs(rOut - rIn) > 0.02 ? 2 : 1, span = (steps - 1) * 16 * t.p;
      const lo = inEnd + 4 * t.p, hi = outStart - 4 * t.p - span;
      let m = t.s + Math.round(((inEnd + outStart) / 2 - span / 2 - t.s) / t.p / 16) * 16 * t.p;
      if (m < lo || m > hi) m = t.s + Math.round(((lo + hi) / 2 - t.s) / t.p) * t.p;
      for (let k = 1; k <= steps; k++) ev.push({ s: m + (k - 1) * 16 * t.p, r: rIn + (rOut - rIn) * k / steps });
    }
    t.segs = ev; t.rIn = rIn; t.rOut = rOut;
  });
  const clips = [], chapters = [], marks = [];
  const fxClip = (id, at) => { if (!id || !mxSounds.some(x => x.id === id)) return; clips.push({ src: { kind: 's', id }, at: Math.max(0, at - (FXLEAD[id] || 0)), gain: fxv }); };
  let fxn = 0;
  const have = id => mxSounds.some(x => x.id === id);
  const rot = arr => { const a = arr.filter(have); return a.length ? a[fxn++ % a.length] : ''; };
  const D = 'u:Dancehall DJ Sound Effects/';
  const autoFx = st => st === 'fade' ? rot(['laser', D + 'Horn.wav', D + 'Siren.wav', D + 'Iron Bang.wav', D + 'Wicked.wav', D + 'Sound De Big Ting.wav', D + 'Yeah Man.wav'])
    : st === 'rewind' ? rot([D + 'Pull up.wav', D + 'Wheel and Come Again.wav', D + 'Pull Up-2.wav', 'rewind', D + 'Pull U African.wav'])
    : st === 'echo' ? rot(['laser', D + 'Laser Shot.wav', D + 'Whoosh.wav', D + 'Hey Look Ya.wav'])
    : rot([D + 'Gunshots and Explosion.wav', D + 'Gunshot-3.wav', D + 'Gun Shots.wav', D + 'Sound Bad.wav']);
  const pick = tr => tr.fx === 'auto' ? (MX.opts.fx === 'none' ? '' : autoFx(tr.style)) : tr.fx;
  let at = 0;
  T.forEach((t, i) => {
    const c = { src: { kind: t.it.kind, id: t.it.id }, in: t.s, out: t.e, segs: t.segs, at, gain: Math.max(-12, Math.min(12, med - t.I.rms)), fin: null, fout: null, bass: [], track: i };
    t.clip = c; clips.push(c);
  });
  // Placement de chaque morceau d'après la transition précédente
  T[0].clip.at = 0;
  if (MX.opts.intro) fxClip(MX.opts.intro, 0.3 + (FXLEAD[MX.opts.intro] || 0));
  chapters.push({ s: 0, i: 0 });
  TR.forEach(tr => {
    const a = T[tr.i], b = T[tr.i + 1], A = a.clip, B = b.clip;
    const len = mxSegLen(A, A.out), tEnd = A.at + len;
    let anchor;
    if (tr.style === 'fade') {
      const o = a.e - L * a.p, midS = a.e - (L / 2) * a.p;
      const tO = A.at + mxSegLen(A, o), tMid = A.at + mxSegLen(A, midS);
      B.at = tO;
      A.fout = [tMid - A.at, len - (tMid - A.at)];
      B.fin = [0, mxSegLen(B, b.s + (L / tr.f / 2) * b.p)];
      B.bass.push([B.at, tMid]); A.bass.push([tMid, tEnd + 0.05]);
      anchor = tMid;
    } else if (tr.style === 'rewind') {
      A.fout = [len - 0.04, 0.04];
      const back = Math.min(2.4, a.e - a.s - 1), sp = 2.2;
      clips.push({ src: A.src, in: a.e - back, out: a.e, rev: true, speed: sp, at: tEnd, gain: A.gain - 1, fout: [back / sp - 0.15, 0.15] });
      B.at = tEnd + back / sp + 0.3; B.fin = [0, 0.01];
      anchor = B.at;
    } else if (tr.style === 'echo') {
      A.fout = [len - 0.03, 0.03];
      clips.push({ src: A.src, in: a.e - a.p, out: a.e, at: tEnd, gain: A.gain, echo: { d: Math.round(a.p * 1000) }, fout: [a.p, 4 * a.p] });
      B.at = tEnd + 4 * a.p; B.fin = [0, 0.01];
      anchor = tEnd;
    } else {
      A.fout = [len - 0.03, 0.03];
      B.at = tEnd; B.fin = [0, 0.01];
      anchor = tEnd;
    }
    tr.anchor = anchor; tr.tStart = B.at;
    fxClip(pick(tr), anchor);
    chapters.push({ s: tr.style === 'fade' ? anchor : B.at, i: tr.i + 1 });
  });
  const last = T[T.length - 1].clip, lastLen = mxSegLen(last, last.out);
  last.fout = [Math.max(0, lastLen - 8 * T[T.length - 1].p), 8 * T[T.length - 1].p];
  const duration = last.at + lastLen;
  T.forEach(t => { t.clip.len = mxSegLen(t.clip, t.clip.out); });
  const ch = chapters.map((c, k) => ({ s: c.s, e: k + 1 < chapters.length ? chapters[k + 1].s : duration, title: (T[c.i].name.a ? T[c.i].name.a + ' - ' : '') + T[c.i].name.t }));
  return { T, TR, clips, duration, chapters: ch };
}
// Conversion vers le format du moteur (+ découpe d'une fenêtre pour la pré-écoute)
function mxExport(plan, t0, t1){
  const out = [];
  for (const c0 of plan.clips) {
    const c = JSON.parse(JSON.stringify(c0));
    const len = c.segs ? c.len : c.rev ? (c.out - c.in) / c.speed : c.echo ? 5 * c.echo.d / 1000 + (c.out - c.in) : 4;
    if (t0 != null && (c.at >= t1 || c.at + len <= t0)) continue;
    if (t0 != null) {
      if (c.at < t0) {
        const rel = t0 - c.at;
        if (c.segs) {
          const ns = mxSrcAt(c, rel); let k = 0; while (k + 1 < c.segs.length && c.segs[k + 1].s <= ns) k++;
          c.segs = [{ s: ns, r: c.segs[k].r }].concat(c.segs.slice(k + 1)); c.in = ns;
        } else if (c.src.kind === 's') { c.in = rel; c.out = 600; }
        else continue;   // rewind / écho commencés avant la fenêtre : ignorés
        c.at = t0;
        ['fin', 'fout'].forEach(k2 => { if (!c[k2]) return; let [st, d] = c[k2]; st -= rel; if (st + d <= 0) { c[k2] = null; return; } if (st < 0) { d += st; st = 0; } c[k2] = [st, d]; });
      }
      if (c.segs && c.at + mxSegLen(c, c.out) > t1 + 1) c.out = mxSrcAt(c, t1 + 1 - c.at);
      c.at -= t0; c.bass = (c.bass || []).map(([a, b]) => [a - t0, b - t0]).filter(([, b]) => b > 0);
    }
    const r = { src: c.src, at: Math.round(c.at * 1000) / 1000, gain: c.gain || 0 };
    if (c.in != null) { r.in = c.in; r.out = c.out; }
    if (c.segs) { r.r0 = c.segs[0].r; r.cmds = c.segs.slice(1).map(g => [Math.round((g.s - c.in) * 10000) / 10000, Math.round(g.r * 100000) / 100000]); }
    ['rev', 'speed', 'echo', 'fin', 'fout'].forEach(k => { if (c[k]) r[k] = c[k]; });
    if (c.bass && c.bass.length) r.bass = c.bass;
    out.push(r);
  }
  return out;
}

/* --- Rendu de l'interface --- */
const fmtL = s => { s = Math.round(s); const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), x = s % 60; return h ? `${h} h ${String(m).padStart(2, '0')}` : `${m} min ${String(x).padStart(2, '0')}`; };
const pct = r => (r >= 1 ? '+' : '−') + Math.abs((r - 1) * 100).toFixed(1).replace('.', ',') + ' %';
function mxSoundOpts(sel, withAuto){
  return (withAuto ? `<option value="auto" ${sel === 'auto' ? 'selected' : ''}>Effet auto</option>` : '') + `<option value="" ${sel === '' ? 'selected' : ''}>${withAuto ? 'Sans effet' : 'Aucune'}</option>`
    + mxSounds.map(x => `<option value="${esc(x.id)}" ${sel === x.id ? 'selected' : ''}>${esc(x.label)}${x.user ? ' (perso)' : ''}</option>`).join('');
}
async function mxSoundsLoad(){
  let r; try { r = await api('/api/mxsounds', {}); mxSounds = r.sounds || []; } catch { return; }
  if (r.voices === 'preparation') setTimeout(() => { if (!$('#v-mx').hidden) mxSoundsLoad(); }, 4000);
  $('#mxsounds').innerHTML = mxSounds.map(x => `<button class="mxsnd ${x.user ? 'user' : ''}" data-snd="${esc(x.id)}">${PLAY_IC}${esc(x.voice ? '« ' + x.label + ' »' : x.label)}</button>`).join('');
  $('#mxintro').innerHTML = mxSoundOpts(MX.opts.intro, false);
  mxKey = ''; mxRender();
}
function mxRender(){
  if (!state || $('#v-mx').hidden) return;
  const inf = MXI(), plan = mxPlan();
  const key = JSON.stringify([MX.items, MX.opts, MX.tr, inf, mxSounds.length, mxPrev, (state.history || []).length]);
  if (key === mxKey) return; mxKey = key;
  document.querySelectorAll('#v-mx .seg[id]').forEach(sg => { const k = { mxorder: 'order', mxdur: 'dur', mxlen: 'len', mxfx: 'fx' }[sg.id]; sg.querySelectorAll('button').forEach(b => b.classList.toggle('on', String(MX.opts[k]) === b.dataset.v)); });
  $('#mxstyle').value = MX.opts.style; $('#mxfxvol').value = MX.opts.fxVol; $('#mxfxvolv').textContent = MX.opts.fxVol + ' dB';
  if ($('#mxintro').options.length) $('#mxintro').value = MX.opts.intro;
  if (document.activeElement !== $('#mxtitle')) $('#mxtitle').value = MX.opts.title;
  const n = MX.items.length, todo = MX.items.filter(it => { const i = inf[it.id]; return !i || i.v !== 1; }).length;
  $('#mxcount').textContent = n ? `${n} morceau${n > 1 ? 'x' : ''}` : '';
  $('#mxana').innerHTML = todo ? `<div class="mxana">Analyse du tempo, de la tonalité et du volume… ${n - todo} / ${n}<div class="bar"><i style="width:${Math.round((n - todo) * 100 / n)}%"></i></div></div>` : '';
  if (!n) { $('#mxlist').innerHTML = `<div class="mxempty">Ajoute un dossier de MP3 (un artiste, plusieurs artistes, sous-dossiers compris)<br>ou des morceaux de ta bibliothèque.<br><br>YT MP3 analyse chaque morceau, les range par tempo, les enchaîne calés sur le rythme<br>et crée un seul fichier MP3, avec sirènes, rewinds et effets si tu le souhaites.</div>`; }
  else {
    const T = plan ? plan.T : [], TR = plan ? plan.TR : [], idx = Object.fromEntries(T.map((t, i) => [t.it.id, i]));
    let html = '';
    MX.items.forEach((it, k) => {
      const nm = mxName(it), I = inf[it.id], ti = idx[it.id];
      const tin = ti > 0 ? TR[ti - 1] : null;
      const info = !I || I.v !== 1 ? 'analyse en attente…' : I.bad ? '<span class="bad">illisible ou sans rythme : ignoré</span>'
        : ti === undefined ? '<span class="bad">trop court : ignoré</span>'
        : `${fr1(I.bpm)} BPM${I.key && I.key.cam ? ' · ' + I.key.cam : ''} · ${fmtT(T[ti].e - T[ti].s)}${tin && tin.style === 'fade' && Math.abs(tin.rIn - 1) > 0.002 ? ` · entre à ${pct(tin.rIn)}` : ''}`;
      html += `<div class="mxtrk" draggable="true" data-k="${k}"><span class="num">${ti === undefined ? '–' : ti + 1}</span>
        <div class="meta"><div class="t">${esc(nm.t)}</div><div class="s">${esc(nm.a)}${nm.a ? ' · ' : ''}${info}</div></div>
        <button class="ib" data-mxrm="${k}" title="Retirer">${I_X}</button></div>`;
      const tr = ti !== undefined && ti < TR.length ? TR[ti] : null;
      if (tr && MX.items.slice(k + 1).some(x => idx[x.id] === ti + 1)) {
        const pair = T[ti].it.id + '>' + T[ti + 1].it.id, ov = MX.tr[pair] || {};
        const note = tr.style === 'fade' ? `tempo commun ${fr1(tr.M)} BPM (${fr1(tr.fromBpm)} → ${fr1(tr.toBpm * tr.f)})` : tr.forced ? `tempos trop éloignés (${fr1(tr.fromBpm)} → ${fr1(tr.toBpm)}) : rewind` : '';
        html += `<div class="mxtr"><select data-mxst="${pair}"><option value="" ${!ov.style ? 'selected' : ''}>Style auto (${({ fade: 'calé', rewind: 'rewind', echo: 'écho', cut: 'coupure' })[tr.style]})</option>
          <option value="fade" ${ov.style === 'fade' ? 'selected' : ''}>Fondu calé</option><option value="rewind" ${ov.style === 'rewind' ? 'selected' : ''}>Rewind</option>
          <option value="echo" ${ov.style === 'echo' ? 'selected' : ''}>Sortie en écho</option><option value="cut" ${ov.style === 'cut' ? 'selected' : ''}>Coupure + effet</option></select>
          <select data-mxfx="${pair}">${mxSoundOpts(ov.fx === undefined ? 'auto' : ov.fx, true)}</select>
          <button class="pv ${mxPrev === ti ? 'on' : ''}" data-mxpv="${ti}">${mxPrev === ti ? STOP_IC + 'Arrêter' : PLAY_IC + 'Écouter'}</button>
          ${note ? `<span class="note">${note}</span>` : ''}</div>`;
      }
    });
    $('#mxlist').innerHTML = html;
  }
  $('#mxsum').innerHTML = plan ? `${plan.T.length} morceau${plan.T.length > 1 ? 'x' : ''} · durée ${fmtL(plan.duration)}<br>${plan.TR.filter(t => t.style === 'fade').length} enchaînement(s) calé(s), ${plan.TR.filter(t => t.style !== 'fade').length} rewind / écho / coupure`
    : (n ? 'En attente de l’analyse des morceaux…' : 'Ajoute des morceaux pour commencer.');
  $('#mxgo').disabled = !plan || !!todo || !!(state.mixtape && state.mixtape.status === 'rendu' && !state.mixtape.preview);
}
const I_X = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M6 6l12 12M18 6 6 18"/></svg>';

/* --- Actions --- */
function mxAdd(files){
  const have = new Set(MX.items.map(it => it.kind + ':' + (it.path || it.id)));
  let n = 0;
  files.forEach(f => { const k = f.kind + ':' + (f.path || f.id); if (!have.has(k)) { MX.items.push(f); have.add(k); n++; } });
  mxSave(); mxKey = ''; mxRender();
  toast(n ? `${n} morceau${n > 1 ? 'x' : ''} ajouté${n > 1 ? 's' : ''} à la mixtape` : 'Ces morceaux sont déjà dans la mixtape');
}
$('#mxdir').onclick = async () => {
  try {
    const r = { dir: await pickDir('mx') }; if (!r.dir) return;
    toast('Lecture du dossier…');
    const s2 = await api('/api/mxscan', { dir: r.dir, recursive: true });
    if (s2.error) return toast(s2.error, 'err');
    if (!s2.files.length) return toast('Aucun fichier audio dans ce dossier', 'err');
    mxAdd(s2.files.map(f => ({ kind: 'm', id: f.id, path: f.path, title: f.title, artist: f.artist })));
    if (!MX.opts.title) { MX.opts.title = 'Mixtape ' + r.dir.split(/[\\/]/).filter(Boolean).pop(); mxSave(); mxKey = ''; mxRender(); }
  } catch(err){ toast(err.message, 'err'); }
};
$('#mxclear').onclick = async () => { if (!MX.items.length || !(await askYes('Retirer tous les morceaux de la mixtape ?', 'Tes fichiers ne sont pas touchés.', 'Tout retirer', true))) return; MX.items = []; MX.tr = {}; mxSave(); mxKey = ''; mxRender(); };
$('#mxlist').addEventListener('click', e => {
  const rm = e.target.closest('[data-mxrm]'); if (rm) { MX.items.splice(+rm.dataset.mxrm, 1); mxSave(); mxKey = ''; mxRender(); return; }
  const pv = e.target.closest('[data-mxpv]'); if (pv) mxPreview(+pv.dataset.mxpv);
});
$('#mxlist').addEventListener('change', e => {
  const st = e.target.closest('[data-mxst]'), fx = e.target.closest('[data-mxfx]');
  if (st) { const o = MX.tr[st.dataset.mxst] || {}; if (st.value) o.style = st.value; else delete o.style; MX.tr[st.dataset.mxst] = o; }
  if (fx) { const o = MX.tr[fx.dataset.mxfx] || {}; if (fx.value === 'auto') delete o.fx; else o.fx = fx.value; MX.tr[fx.dataset.mxfx] = o; }
  mxSave(); mxKey = ''; mxRender();
});
let mxDrag = null;
$('#mxlist').addEventListener('dragstart', e => { const t = e.target.closest('.mxtrk'); if (!t) return; mxDrag = +t.dataset.k; t.classList.add('drag'); e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', 'mx'); });
$('#mxlist').addEventListener('dragend', e => { const t = e.target.closest('.mxtrk'); if (t) t.classList.remove('drag'); });
$('#mxlist').addEventListener('dragover', e => { const t = e.target.closest('.mxtrk'); if (mxDrag === null || !t) return; e.preventDefault(); e.stopPropagation(); document.querySelectorAll('.mxtrk.over').forEach(x => x.classList.remove('over')); t.classList.add('over'); });
$('#mxlist').addEventListener('drop', e => {
  const t = e.target.closest('.mxtrk'); if (mxDrag === null || !t) return;
  e.preventDefault(); e.stopPropagation();
  const [m] = MX.items.splice(mxDrag, 1); MX.items.splice(+t.dataset.k, 0, m); mxDrag = null;
  MX.opts.order = 'manuel'; mxSave(); mxKey = ''; mxRender();
});
const mxSeg = (id, k, num) => $('#' + id).onclick = e => { const b = e.target.closest('button'); if (!b) return; MX.opts[k] = num ? +b.dataset.v : b.dataset.v; if (k === 'order' && MX.opts.order !== 'manuel') mxSort(); mxSave(); mxKey = ''; mxRender(); };
mxSeg('mxorder', 'order'); mxSeg('mxdur', 'dur'); mxSeg('mxlen', 'len', true); mxSeg('mxfx', 'fx');
$('#mxstyle').onchange = e => { MX.opts.style = e.target.value; mxSave(); mxKey = ''; mxRender(); };
$('#mxintro').onchange = e => { MX.opts.intro = e.target.value; mxSave(); mxKey = ''; mxRender(); };
$('#mxfxvol').oninput = e => { MX.opts.fxVol = +e.target.value; mxSave(); mxKey = ''; mxRender(); };
$('#mxtitle').oninput = e => { MX.opts.title = e.target.value; mxSave(); };
$('#mxuser').onclick = async () => { try { await api('/api/mxuserdir', {}); toast('Dépose tes sons (MP3, WAV…) dans ce dossier puis reviens ici'); setTimeout(mxSoundsLoad, 4000); } catch {} };
$('#mxsounds').onclick = e => {
  const b = e.target.closest('[data-snd]'); if (!b) return;
  if (mxPrev !== null) mxStopPrev();
  djPauseAll(); djPauseMain();
  const on = b.classList.contains('on');
  document.querySelectorAll('.mxsnd.on').forEach(x => x.classList.remove('on'));
  if (on) { mxAudio.pause(); return; }
  b.classList.add('on'); mxAudio.src = '/son/' + encodeURIComponent(b.dataset.snd); mxAudio.play().catch(() => {});
  mxAudio.onended = () => b.classList.remove('on');
};
// Pré-écoute d'un enchaînement : rendu rapide d'une fenêtre d'environ 35 s autour du passage
let mxWantPrev = null, mxLastN = null;
function mxStopPrev(){ mxAudio.pause(); mxPrev = null; mxWantPrev = null; mxKey = ''; mxRender(); }
async function mxPreview(i){
  if (mxPrev === i) { mxStopPrev(); return; }
  const plan = mxPlan(); if (!plan || !plan.TR[i]) return;
  const tr = plan.TR[i], A = plan.T[i].clip;
  const t0 = Math.max(0, Math.min(tr.anchor - 22, A.at + A.len - (MX.opts.len + 20) * plan.T[i].p)), t1 = tr.anchor + 14;
  mxAudio.pause(); document.querySelectorAll('.mxsnd.on').forEach(x => x.classList.remove('on'));
  try {
    const r = await api('/api/mxrender', { preview: true, plan: { title: 'Aperçu', clips: mxExport(plan, t0, t1), duration: t1 - t0, chapters: [] } });
    if (r.error) return toast(r.error, 'err');
    mxPrev = i; mxWantPrev = { i, seek: Math.max(0, tr.anchor - t0 - 10) }; mxKey = ''; mxRender(); render(r);
  } catch(err){ toast(err.message, 'err'); }
}
$('#mxgo').onclick = async () => {
  const plan = mxPlan(); if (!plan) return;
  if (!MX.opts.title.trim()) { MX.opts.title = 'Mixtape du ' + new Date().toLocaleDateString('fr-FR'); mxSave(); $('#mxtitle').value = MX.opts.title; }
  mxStopPrev();
  try {
    const r = await api('/api/mxrender', { preview: false, plan: { title: MX.opts.title.trim(), clips: mxExport(plan), duration: plan.duration, chapters: plan.chapters } });
    if (r.error) return toast(r.error, 'err');
    render(r);
  } catch(err){ toast(err.message, 'err'); }
};
let mxLastSt = '';
function mxState(m){
  const box = $('#mxprog'); if (!box) return;
  const st = (m.status || '') + (m.preview ? 'p' : '') + (m.n || 0);
  if (st !== mxLastSt) { mxLastSt = st; mxKey = ''; setTimeout(mxRender, 0); }
  if (m.status === 'fini' && m.preview && mxWantPrev && m.n !== mxLastN) {
    mxLastN = m.n; const w = mxWantPrev; mxWantPrev = null;
    djPauseAll(); djPauseMain();
    mxAudio.src = '/mxapercu.mp3?n=' + m.n; mxAudio.currentTime = 0;
    mxAudio.onloadedmetadata = () => { mxAudio.currentTime = w.seek; };
    mxAudio.onended = () => { mxPrev = null; mxKey = ''; mxRender(); };
    mxAudio.play().catch(() => {});
  }
  if (m.status === 'rendu' && !m.preview) box.innerHTML = `<div class="sepline" style="margin-top:12px">Création… ${m.progress} %<div class="bar"><i style="width:${m.progress}%"></i></div><button class="lnk" id="mxcancel">Annuler</button></div>`;
  else if (m.status === 'rendu') box.innerHTML = `<div class="sepline" style="margin-top:12px">Préparation de l’aperçu…<div class="bar ind"><i></i></div></div>`;
  else if (m.status === 'erreur') box.innerHTML = `<p class="st err" style="white-space:normal;margin-top:12px">${esc(m.error)}</p>`;
  else if (m.status === 'fini' && !m.preview && m.id) box.innerHTML = `<p style="margin:12px 0 0;color:var(--ok);font-size:13.5px">✓ Mixtape créée en ${m.secs} s et ajoutée à ta bibliothèque, avec un chapitre par morceau.</p>
    <div class="row" style="margin-top:10px"><button class="btn-ghost" id="mxplay">${PLAY_IC} Écouter</button><button class="btn-ghost" id="mxshow">Afficher le fichier</button></div>`;
  else box.innerHTML = '';
  $('#mxgo').textContent = m.status === 'rendu' && !m.preview ? 'Création en cours…' : 'Créer la mixtape';
  if (m.status === 'rendu' && !m.preview) $('#mxgo').disabled = true;
}
$('#mxprog').addEventListener('click', async e => {
  if (e.target.closest('#mxcancel')) { try { render(await api('/api/mxcancel', {})); } catch {} }
  if (e.target.closest('#mxshow')) api('/api/mxreveal', {}).catch(() => {});
  if (e.target.closest('#mxplay') && state.mixtape && state.mixtape.id) { show('main'); playFrom(state.mixtape.id, 'orig'); }
});
// Ajout depuis la bibliothèque : groupé par artiste
let mxSel = new Set();
function mxLibRender(){
  const q = ($('#mxlq').value || '').toLowerCase(), groups = {};
  (state.history || []).filter(x => x.exists && x.uploader !== 'Mixtape YT MP3' && x.uploader !== 'Mix YT MP3' && (!q || (x.title + ' ' + x.uploader).toLowerCase().includes(q)))
    .forEach(x => (groups[x.uploader || 'Inconnu'] = groups[x.uploader || 'Inconnu'] || []).push(x));
  $('#mxllist').innerHTML = Object.keys(groups).sort((a, b) => a.localeCompare(b, 'fr')).map(a => {
    const g = groups[a], all = g.every(x => mxSel.has(x.id));
    return `<div class="mxlh"><input type="checkbox" data-mxart="${esc(a)}" ${all ? 'checked' : ''}>${esc(a)} <em>${g.length} titre${g.length > 1 ? 's' : ''}</em></div>`
      + g.map(x => `<label><input type="checkbox" data-mxid="${x.id}" ${mxSel.has(x.id) ? 'checked' : ''}><span>${esc(x.title)}</span><em>${esc(x.duration || '')}</em></label>`).join('');
  }).join('') || '<div class="empty" style="padding:20px">Aucun titre</div>';
  $('#mxlsum').textContent = mxSel.size ? `${mxSel.size} sélectionné${mxSel.size > 1 ? 's' : ''}` : '';
}
$('#mxlib').onclick = () => { mxSel = new Set(); $('#mxlq').value = ''; mxLibRender(); $('#mxlibdlg').classList.add('show'); };
$('#mxlq').oninput = mxLibRender;
$('#mxllist').addEventListener('change', e => {
  const a = e.target.closest('[data-mxart]'), c = e.target.closest('[data-mxid]');
  if (a) (state.history || []).filter(x => x.exists && (x.uploader || 'Inconnu') === a.dataset.mxart).forEach(x => a.checked ? mxSel.add(x.id) : mxSel.delete(x.id));
  if (c) c.checked ? mxSel.add(c.dataset.mxid) : mxSel.delete(c.dataset.mxid);
  mxLibRender();
});
$('#mxlclose').onclick = () => $('#mxlibdlg').classList.remove('show');
$('#mxladd').onclick = () => {
  $('#mxlibdlg').classList.remove('show');
  if (mxSel.size) mxAdd((state.history || []).filter(x => mxSel.has(x.id)).map(x => ({ kind: 'h', id: x.id })));
};


/* ===================== Télécommande sur téléphone ===================== */
let telInfo = null, telMsg = { n: 0, text: '' }, telLibS = '', telLibV = 0, telLast = 0, telBusy = false;
const PHONE_IC = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="6" y="2" width="12" height="20" rx="2.5"/><path d="M11 18h2"/></svg>';
$('#telbtn').innerHTML = PHONE_IC + '<span>Téléphone</span>';
function telSay(text){ telMsg = { n: telMsg.n + 1, text }; }
function telLoadQr(){
  return Promise.resolve(typeof qrcode === 'function');   // générateur de QR code intégré (fonctionne sans Internet)
}
async function telRender(){
  const r = telInfo || {}, on = !!r.on;
  $('#telopt').classList.toggle('on', on);
  $('#telnew').hidden = !on;
  if (!on) { $('#telbox').innerHTML = r.error ? `<p class="st err" style="white-space:normal;margin-top:12px">${esc(r.error)}</p>` : ''; return; }
  const u = (r.urls || [])[0];
  if (!u) { $('#telbox').innerHTML = `<p class="st err" style="white-space:normal;margin-top:12px">Ce PC n'est connecté à aucun réseau : branche-le au Wi-Fi ou à la box.</p>`; return; }
  $('#telbox').innerHTML = `<div class="telqr"><div class="qr" id="telqr">Chargement du QR code…</div><div class="u"><b>Scanne ce QR code avec l'appareil photo du téléphone.</b><br><br>Ou tape cette adresse dans son navigateur :<br><code>${esc(u)}</code>${(r.urls || []).length > 1 ? `<br><br>Autres adresses possibles :<br><code>${r.urls.slice(1).map(esc).join('<br>')}</code>` : ''}</div></div>
    <div class="telst ${r.phone ? 'on' : ''}">${r.phone ? '✓ Téléphone connecté' : 'En attente du téléphone…'}</div>${r.phone ? '' : telFwHtml(r.fw || {})}`;
  if (await telLoadQr()) { try { const q = qrcode(0, 'M'); q.addData(u); q.make(); $('#telqr').innerHTML = q.createSvgTag({ cellSize: 4, margin: 0, scalable: true }); } catch {} }
  else $('#telqr').textContent = 'QR code indisponible : tape l’adresse à droite.';
}
// Pare-feu Windows : c'est lui qui bloque le téléphone quand la page ne s'ouvre pas (« le serveur ne répondait plus »)
function telFwHtml(f){
  if (f.st === 'bloque') return `<div class="telfw"><b>La page ne s’ouvre pas sur le téléphone ?</b><span>Le pare-feu de Windows bloque la connexion${/Public/.test(f.prof || '') ? ' (ton Wi-Fi est classé « réseau public » sur ce PC)' : ''}${f.blk ? ', et PowerShell a été refusé une fois' : ''}. Un clic suffit pour autoriser la télécommande, uniquement pour les appareils de ta maison.</span><button class="go sm" id="telfwb">Autoriser le téléphone dans le pare-feu</button><small>Windows va demander « Voulez-vous autoriser cette application à apporter des modifications ? » : réponds <b>Oui</b>.</small></div>`;
  if (f.st === 'verif') return `<div class="telfw ok"><span>Vérification du pare-feu Windows…</span></div>`;
  if (f.st === 'ok') return `<div class="telfw ok"><span>✓ Pare-feu Windows : télécommande autorisée. Si la page ne s’ouvre toujours pas : vérifie que le téléphone n’est pas sur le Wi-Fi « invité » de la box, et qu’un antivirus (Norton, Avast, Kaspersky…) n’a pas son propre pare-feu.</span></div>`;
  return '';
}
$('#telbox').addEventListener('click', async e => {
  if (!e.target.closest('#telfwb')) return;
  e.target.closest('#telfwb').disabled = true; toast('Réponds « Oui » à la question de Windows…');
  try { const r = await api('/api/remotefw', {}); telInfo = r.remote; telRender(); if (r.error) toast(r.error, 'err'); } catch (err) { toast(err.message, 'err'); }
});
async function telRefresh(fw){ try { telInfo = (await api('/api/remoteinfo', fw ? { fw: true } : {})).remote; telRender(); } catch {} }
$('#telbtn').onclick = () => { $('#teldlg').classList.add('show'); telRefresh(true); };
$('#telclose').onclick = () => $('#teldlg').classList.remove('show');
$('#telopt').onclick = async () => { try { telInfo = (await api('/api/remoteset', { on: !(telInfo && telInfo.on) })).remote; telRender(); } catch(err){ toast(err.message, 'err'); } };
$('#telnew').onclick = async () => { if (!(await askYes('Créer un nouveau lien secret ?', 'L’ancien lien ne marchera plus : le téléphone devra rescanner le QR code.', 'Créer un nouveau lien'))) return; try { telInfo = (await api('/api/remotenewkey', {})).remote; telRender(); } catch {} };
setInterval(() => { if ($('#teldlg').classList.contains('show')) telRefresh(); }, 3000);

function telStatus(){
  const info = LSJ.get('djinfo', {});
  return {
    t: Date.now(), xf: DJ.xf, mix: !!DJ.mix, auto: !!DJ.auto, next: djMixTarget() ? 'B' : 'A', msg: telMsg, libv: telLibV,
    decks: DJ.d.map(d => { const x = d.id && byId(d.id); return { id: d.id, title: x ? x.title : '', artist: x ? x.uploader : '', cover: x ? coverUrl(x.vid, x.thumb) : '', bpm: d.bpm ? d.bpm * (d.el.playbackRate || 1) : 0, key: d.key && d.key.cam || '', playing: !d.el.paused, cur: d.el.currentTime || 0, dur: d.el.duration || 0, sync: !!d.sync, vol: d.vol }; }),
    fx: PAD_FX, smp: (djSmpList.length ? smpLayout().slots : []).map((id, i) => [smpById(id), i]).filter(([x]) => x).map(([x, i]) => ({ id: x.id, label: x.label, c: SMP_COL[i % 8], on: [smpOn(x.id, 0), smpOn(x.id, 1)] }))
  };
}
function telLib(){
  const info = LSJ.get('djinfo', {});
  return JSON.stringify((state.history || []).filter(x => x.exists && x.uploader !== 'Mixtape YT MP3').map(x => { const i = info[x.id] || {}; return { id: x.id, t: x.title, a: x.uploader, bpm: i.bpm || 0, key: i.key && i.key.cam || '' }; }));
}
const telHold = {};
function telExec(c){
  const d = DJ.d[c.d === 1 ? 1 : 0];
  switch (c.c) {
    case 'play': if (!d.id) telSay(`Platine ${d.L} vide`); else d.toggle(); break;
    case 'cue': d.cueBtn(); break;
    case 'sync': d.syncBtn(); break;
    case 'vol': { const v = d.root.querySelector('.dk-vol'); v.value = Math.max(0, Math.min(100, +c.v)); v.dispatchEvent(new Event('input')); break; }
    case 'xf': djStopMix(); DJ.xf = Math.max(0, Math.min(1000, +c.v)) / 1000; $('#xf').value = Math.round(DJ.xf * 1000); djApplyXf(); djMixBtn(); break;
    case 'mix': djAutoMix(); break;
    case 'auto': autoToggle(); break;
    case 'smp': if (djSmpList.some(x => x.id === c.id)) djSmp(c.id, c.d === 1 ? 1 : 0); break;
    case 'fxdown': case 'fxhold': {
      if (!PAD_FX.some(f => f.k === c.k)) break;
      const key = d.i + c.k;
      if (c.c === 'fxdown' && !telHold[key]) djFxOn(d, c.k);
      clearTimeout(telHold[key]); telHold[key] = setTimeout(() => { delete telHold[key]; djFxOff(d, c.k); }, 5000);   // sécurité si le téléphone décroche
      break;
    }
    case 'fxup': { const key = d.i + c.k; if (telHold[key] !== undefined) { clearTimeout(telHold[key]); delete telHold[key]; djFxOff(d, c.k); } break; }
    case 'load': {
      const x = byId(c.id); if (!x || !x.exists) break;
      if (djOnAir(d)) {
        const o = DJ.d[1 - d.i];
        if (!djOnAir(o)) { djLoad(o.i, c.id); telSay(`La platine ${d.L} joue : « ${x.title} » mis sur la platine ${o.L}`); }
        else telSay('Les deux platines jouent : attends la fin de l’enchaînement');
      } else { djLoad(d.i, c.id); telSay(`« ${x.title} » chargé sur la platine ${d.L}`); }
      break;
    }
  }
}
async function telTick(){
  if (telBusy || !state || !state.remoteOn) return;
  telBusy = true;
  try {
    const now = performance.now(); let st = 'null', lib = 'null';
    if (now - telLast > 500) {
      telLast = now;
      const l = telLib(); if (l !== telLibS) { telLibS = l; telLibV++; lib = l; }
      st = JSON.stringify(telStatus());
    }
    const r = await fetch('/api/remote', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{"status":' + st + ',"lib":' + lib + '}' });
    const j = await r.json();
    (j.cmds || []).forEach(c => { try { if (!djSmpList.length) djSmpLoad(); telExec(c); } catch {} });
  } catch {}
  telBusy = false;
}
setInterval(telTick, 200);


/* ===================== Import d'un pack de sons ===================== */
let packLast = '';
document.addEventListener('click', async e => {
  if (!e.target.closest('[data-packimp]')) return;
  try {
    const sel = await pickDir('pack'); if (!sel) return;
    const r = await api('/api/packimport', { paths: sel });
    if (r.error) toast(r.error, 'err'); else { toast('Import du pack en cours…'); render(r); }
  } catch(err){ toast(err.message, 'err'); }
});
function packState(m){
  const k = (m.status || '') + m.done + '/' + m.total;
  if (k === packLast) return; packLast = k;
  if (m.status === 'import') toast(m.total ? `Import des sons : ${m.done} / ${m.total}` : 'Ouverture du pack…');
  if (m.status === 'fini' || m.status === 'erreur') {
    if (m.status === 'erreur') toast(m.error, 'err');
    api('/api/packdone', {}).catch(() => {});
    djSmpLoad(); if (typeof mxSoundsLoad === 'function') mxSoundsLoad();
  }
}

/* ===================== Enregistrer sa voix (micro) ===================== */
const VX = { rec: null, stream: null, t0: 0, timer: null, has: false, fx: 'sound', audio: new Audio() };
function voixOpen(){ $('#voixdlg').classList.add('show'); if (VX.mode === 'txt') ttsVoices(); }
VX.mode = 'mic'; VX.rate = 0;
$('#vxmode').onclick = e => {
  const b = e.target.closest('button'); if (!b || VX.rec) return;
  VX.mode = b.dataset.v; $('#vxmode').querySelectorAll('button').forEach(x => x.classList.toggle('on', x === b));
  $('#vxmic').hidden = VX.mode !== 'mic'; $('#vxtxtbox').hidden = VX.mode !== 'txt';
  if (VX.mode === 'txt') { ttsVoices(); setTimeout(() => $('#vxtxt').focus(), 30); }
};
$('#vxrate').onclick = e => { const b = e.target.closest('button'); if (!b) return; VX.rate = +b.dataset.v; $('#vxrate').querySelectorAll('button').forEach(x => x.classList.toggle('on', x === b)); };
// Voix Windows installées : une voix anglaise d'homme par défaut (meilleure pour « pull up », « big up »…)
async function ttsVoices(){
  if (VX.voices) return;
  let r; try { r = await api('/api/ttsvoices', {}); } catch { return; }
  VX.voices = r.voices || [];
  const sel = $('#vxvoice'), lang = l => l.startsWith('en') ? 'anglais' : l.startsWith('fr') ? 'français' : l;
  if (!VX.voices.length) { sel.innerHTML = '<option value="">Aucune voix Windows trouvée</option>'; $('#vxsay').disabled = true;
    $('#vxtt').textContent = 'Ajoute une voix dans Paramètres Windows > Heure et langue > Voix, puis relance YT MP3'; return; }
  const sorted = [...VX.voices].sort((a, b) => (b.lang.startsWith('en') - a.lang.startsWith('en')) || (b.male - a.male));
  const saved = LSJ.get('ttsvoice', '');
  sel.innerHTML = sorted.map(v => `<option value="${esc(v.name)}">${esc(v.name.replace(/^Microsoft\s+/, '').replace(/\s+Desktop$/, ''))} · ${lang(v.lang)} · ${v.male ? 'homme' : 'femme'}</option>`).join('');
  if (saved && VX.voices.some(v => v.name === saved)) sel.value = saved;
}
$('#vxvoice').onchange = () => LSJ.set('ttsvoice', $('#vxvoice').value);
$('#vxsay').onclick = async () => {
  const text = $('#vxtxt').value.trim(); if (!text) { toast('Écris d’abord ce que la voix doit dire', 'err'); $('#vxtxt').focus(); return; }
  const b = $('#vxsay'); b.disabled = true; $('#vxtt').textContent = 'La voix se prépare…';
  try {
    const r = await api('/api/tts', { text, voice: $('#vxvoice').value, rate: VX.rate });
    if (r.error) throw new Error(r.error);
    for (let k = 0; k < 120; k++) {
      await new Promise(res => setTimeout(res, 400));
      const st = await api('/api/ttsstate', { preset: VX.fx });
      if (st.state === 'preparation') continue;
      if (st.state === 'erreur') throw new Error(st.error || 'Voix impossible');
      VX.has = true; voixUi(); $('#vxtt').textContent = 'Écoute le résultat, change d’effet si tu veux, puis garde-le';
      if (!$('#vxname').value.trim()) $('#vxname').value = text.replace(/[\s!?.,;:]+$/, '').slice(0, 40).trim();
      voixPlay(); break;
    }
  } catch (err) { toast(err.message, 'err'); $('#vxtt').textContent = 'Réessaie'; }
  b.disabled = false;
};
function voixUi(){
  $('#vxbtn').classList.toggle('on', !!VX.rec);
  $('#vxbtn').textContent = VX.rec ? '■ STOP' : '● ENREGISTRER';
  $('#vxplay').disabled = !VX.has || !!VX.rec; $('#vxkeep').disabled = !VX.has || !!VX.rec;
}
async function voixStart(){
  try { VX.stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: true, autoGainControl: true } }); }
  catch { toast('Micro introuvable ou refusé : autorise le micro pour YT MP3', 'err'); return; }
  const chunks = [], mr = new MediaRecorder(VX.stream, { mimeType: 'audio/webm;codecs=opus' });
  const ac = new (window.AudioContext || window.webkitAudioContext)(), an = ac.createAnalyser(); an.fftSize = 512; ac.createMediaStreamSource(VX.stream).connect(an);
  const buf = new Float32Array(an.fftSize);
  mr.ondataavailable = e => { if (e.data.size) chunks.push(e.data); };
  mr.onstop = async () => {
    VX.stream.getTracks().forEach(t => t.stop()); ac.close(); clearInterval(VX.timer); $('#vxlvl').style.width = '0';
    VX.rec = null; voixUi(); $('#vxt').textContent = 'Préparation…';
    try {
      const r = await (await fetch('/api/voixrec?preset=' + VX.fx, { method: 'POST', headers: { 'Content-Type': 'application/octet-stream' }, body: new Blob(chunks, { type: 'audio/webm' }) })).json();
      if (r.error) { toast(r.error, 'err'); $('#vxt').textContent = 'Réessaie'; return; }
      VX.has = true; voixUi(); $('#vxt').textContent = 'Écoute le résultat, change d’effet si tu veux, puis garde-le'; voixPlay();
    } catch { toast('Envoi impossible', 'err'); }
  };
  mr.start(250); VX.rec = mr; VX.t0 = performance.now(); voixUi();
  VX.timer = setInterval(() => {
    an.getFloatTimeDomainData(buf); let m = 0; for (const v of buf) m = Math.max(m, Math.abs(v));
    $('#vxlvl').style.width = Math.min(100, m * 130) + '%';
    const el = (performance.now() - VX.t0) / 1000; $('#vxt').textContent = el.toFixed(1).replace('.', ',') + ' s';
    if (el >= 15 && VX.rec) VX.rec.stop();
  }, 50);
}
function voixPlay(){ djPauseAll(); djPauseMain(); VX.audio.src = '/son/apercu?n=' + Date.now(); VX.audio.play().catch(() => {}); }
$('#vxbtn').onclick = () => { if (VX.rec) VX.rec.stop(); else voixStart(); };
$('#vxplay').onclick = voixPlay;
$('#vxclose').onclick = () => { if (VX.rec) VX.rec.stop(); VX.audio.pause(); $('#voixdlg').classList.remove('show'); };
$('#vxfx').onclick = async e => {
  const b = e.target.closest('button'); if (!b) return;
  VX.fx = b.dataset.v; $('#vxfx').querySelectorAll('button').forEach(x => x.classList.toggle('on', x === b));
  if (!VX.has) return;
  try { const r = await api('/api/voixfx', { preset: VX.fx }); if (r.error) toast(r.error, 'err'); else voixPlay(); } catch {}
};
$('#vxkeep').onclick = async () => {
  try {
    const r = await api('/api/voixkeep', { name: $('#vxname').value.trim() || 'Ma voix' });
    if (r.error) return toast(r.error, 'err');
    toast('Son ajouté au sampler et à la Mixtape', 'ok'); VX.has = false; voixUi(); $('#vxname').value = ''; $('#vxt').textContent = '15 secondes maximum';
    djSmpList = r.sounds || djSmpList; djSmpRender(); { const L = smpLayout(), i = L.slots.indexOf(r.id); if (i >= 0) { DJ.bank = Math.floor(i / 8); djSmpRender(); } }
    if (typeof mxSoundsLoad === 'function') mxSoundsLoad();
  } catch(err){ toast(err.message, 'err'); }
};


/* ===================== Copilote : demandes en langage courant, suggestions ===================== */
const cpNorm = t => String(t || '').toLowerCase().normalize('NFD').replace(/[̀-ͯ]/g, '').replace(/[^a-z0-9 ]+/g, ' ').replace(/\s+/g, ' ').trim();
const CP_STOP = new Set('de du des le la les un une et a au aux pour avec sans sur dans en mes mon ma moi me ce cet cette qui que quoi il y titre titres morceau morceaux son sons chanson chansons musique musiques truc trucs bpm tempo autour vers environ entre apres compatible compatibles enchainer suite suivant cours platine joue lis mets charge trouve cherche donne veux voudrais stp svp derniers dernier recents recent nouveaux lent lents rapide rapides'.split(' '));
const cpLib = () => (state && state.history || []).filter(x => x.exists && x.uploader !== 'Mix YT MP3' && x.uploader !== 'Mixtape YT MP3');
function cpFind(q, lib){
  const w = cpNorm(q).split(' ').filter(t => t.length > 1 && !CP_STOP.has(t)); if (!w.length) return [];
  return (lib || cpLib()).map(x => { const h = ' ' + cpNorm(x.title + ' ' + x.uploader) + ' '; return [x, w.filter(t => h.includes(t)).length / w.length]; })
    .filter(([, sc]) => sc >= 0.6).sort((a, b) => b[1] - a[1]).map(([x]) => x);
}
const PLAY_SVG = '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M7 4v16l13-8z"/></svg>';
function cpRow(x){
  const i = djInfo(x.id) || {};
  return `<div class="cprow" data-id="${x.id}"><div class="meta"><div class="t">${esc(x.title)}</div><div class="s">${esc(x.uploader)}${x.duration ? ' · ' + esc(x.duration) : ''}</div></div>
    <span class="mono">${i.bpm ? fr1(i.bpm) + ' BPM' : ''}</span><span class="keyc">${i.key && i.key.cam || ''}</span>
    <button data-cp="play" title="Écouter" aria-label="Écouter">${PLAY_SVG}</button><button data-cp="a" title="Charger sur la platine A">A</button><button data-cp="b" title="Charger sur la platine B">B</button><button data-cp="set" title="Ajouter à la liste de soirée">+</button></div>`;
}
// Morceau de référence : celui d'une platine à l'antenne, sinon celui du lecteur
function cpCurrent(){
  const d = DJ.d.find(x => djOnAir(x)) || DJ.d.find(x => x.id && !x.el.paused);
  if (d) return byId(d.id);
  return (P.id && byId(P.id)) || null;
}
function cpParse(text){
  const q = cpNorm(text); let m;
  if (/\bmixtape\b/.test(q)) { m = q.match(/(\d{1,3})\s*(min|mn|minutes?)\b/); const h = q.match(/\b(\d)\s*h(eures?)?\b/); return { kind: 'mixtape', minutes: m ? +m[1] : h ? +h[1] * 60 : 30, recent: /\b(derniers?|recents?|nouveaux|nouveautes)\b/.test(q), q }; }
  if (m = q.match(/^(?:separe|separer|isole|isoler)\s+(?:la voix et l instru(?:mental)? de |les? voix de |la voix de |l instru(?:mental)? de )?(.+)/)) return { kind: 'sep', q: m[1] };
  if (m = q.match(/^(?:charge|charger|mets|met|mettre|envoie)\s+(.+?)\s+sur\s+(?:la\s+)?(?:platine\s+)?([ab])$/)) return { kind: 'load', q: m[1], deck: m[2] === 'a' ? 0 : 1 };
  if (m = q.match(/^(?:joue|jouer|lis|lire|ecoute|ecouter|lance|lancer)\s+(.+)/)) return { kind: 'play', q: m[1] };
  const f = {}; let rest = q;
  const cut = re => { const r = rest.match(re); if (r) rest = rest.replace(r[0], ' '); return r; };
  if (m = cut(/(?:apres|compatibles? avec|qui va avec|pour enchainer(?: apres| avec)?|a la suite de)\s+(.+)$/)) {
    const k = m[1].match(/^(1[0-2]|[1-9])\s?([ab])$/);
    if (k) f.key = k[1] + k[2].toUpperCase(); else if (/morceau en cours|ce morceau|ca$|celui en cours|la platine/.test(m[1])) f.afterCur = true; else f.after = m[1];
  }
  if (m = cut(/entre\s+(\d{2,3})\s+et\s+(\d{2,3})(?:\s*bpm)?/)) { f.lo = +m[1]; f.hi = +m[2]; }
  else if (m = cut(/(\d{2,3})\s*(?:a|-)\s*(\d{2,3})\s*bpm/)) { f.lo = +m[1]; f.hi = +m[2]; }
  else if (m = cut(/(\d{2,3})\s*bpm/)) { f.lo = +m[1] - 4; f.hi = +m[1] + 4; }
  if (!f.key && (m = cut(/\b(1[0-2]|[1-9])([ab])\b/))) f.key = m[1] + m[2].toUpperCase();
  if (cut(/\b(lents?|calmes?|doux|slow)\b/)) f.hi = Math.min(f.hi || 999, 100);
  if (cut(/\b(rapides?|qui bouge|energiques?)\b/)) f.lo = Math.max(f.lo || 0, 118);
  if (cut(/\b(compatibles?|pour enchainer|la suite|suivant)\b/) && !f.after && !f.key) f.afterCur = true;
  if (cut(/\b(sans voix|instrumentaux?|instru|karaoke)\b/)) f.instru = true;
  if (cut(/\b(derniers?|recents?|nouveaux|nouveautes)\b/)) f.recent = true;
  if (!Object.keys(f).length) return null;
  f.words = rest.split(' ').filter(t => t.length > 1 && !CP_STOP.has(t) && !/^\d+$/.test(t)).join(' ');
  return { kind: 'filter', f };
}
// Applique un filtre à la bibliothèque : { list, note }
function cpFilter(f){
  let lib = cpLib().filter(x => !x.fromMix), notes = [], ref = null;
  const total = lib.length, missing = lib.filter(x => !(djInfo(x.id) || {}).bpm).length;
  if (f.after) { ref = cpFind(f.after)[0]; if (!ref) return { list: [], note: `Je ne trouve pas « ${f.after} » dans ta bibliothèque.` }; }
  if (f.afterCur) { ref = cpCurrent(); if (!ref) return { list: [], note: 'Aucun morceau en cours : lance une lecture ou précise un titre (« compatible avec … »).' }; }
  if (f.words) { const hit = cpFind(f.words, lib); if (hit.length) { lib = hit; notes.push(`« ${f.words} »`); } else notes.push(`« ${f.words} » ignoré (je ne connais pas le genre des morceaux, seulement leur titre et leur artiste)`); }
  if (f.lo || f.hi) { const lo = f.lo || 0, hi = f.hi || 999; lib = lib.filter(x => { const b = (djInfo(x.id) || {}).bpm; return b && ((b >= lo && b <= hi) || (b * 2 >= lo && b * 2 <= hi) || (b / 2 >= lo && b / 2 <= hi)); }); notes.push(f.lo && f.hi && f.hi < 999 ? `${f.lo} à ${f.hi} BPM` : f.lo ? `plus de ${f.lo} BPM` : `moins de ${f.hi} BPM`); }
  if (f.key) { lib = lib.filter(x => djKeyOk({ cam: f.key }, (djInfo(x.id) || {}).key)); notes.push(`tonalité compatible avec ${f.key}`); }
  if (ref) {
    const ri = djInfo(ref.id) || {};
    if (!ri.bpm) return { list: [], note: `« ${ref.title} » n'est pas encore analysé : réessaie dans un instant.` };
    lib = lib.filter(x => { if (x.id === ref.id) return false; const i = djInfo(x.id) || {}; if (!i.bpm) return false; let r = i.bpm / ri.bpm; [2, 0.5].forEach(k => { if (Math.abs(r * k - 1) < Math.abs(r - 1)) r *= k; }); return Math.abs(r - 1) <= 0.08 && (!ri.key || !ri.key.cam || !i.key || !i.key.cam || djKeyOk(ri.key, i.key)); })
      .sort((a, b) => Math.abs(djInfo(a.id).bpm - ri.bpm) - Math.abs(djInfo(b.id).bpm - ri.bpm));
    notes.push(`s'enchaîne avec « ${ref.title} » (${fr1(ri.bpm)} BPM${ri.key && ri.key.cam ? ', ' + ri.key.cam : ''})`);
  }
  if (f.instru) { lib = lib.filter(x => x.instru); notes.push('version instrumentale disponible'); }
  if (f.recent) { lib = lib.slice(0, 15); notes.push('les plus récents'); }
  let note = notes.join(' · ');
  if (missing && (f.lo || f.hi || f.key || ref)) note += ` — ${missing} titre${missing > 1 ? 's' : ''} sur ${total} pas encore analysé${missing > 1 ? 's' : ''}`;
  return { list: lib.slice(0, 40), note };
}
function cpShow(title, note, list){
  $('#cptitle').textContent = title; $('#cpnote').textContent = note || ''; $('#cpnote').hidden = !note;
  $('#cplist').innerHTML = list.map(cpRow).join('');
  $('#cpsec').hidden = false;
}
$('#cpclose').onclick = () => { $('#cpsec').hidden = true; };
// Choisit les morceaux d'une mixtape : des tempos proches, pour une durée donnée
function cpMixtapePick(minutes, recent){
  let lib = cpLib().filter(x => !x.fromMix && (djInfo(x.id) || {}).bpm && secsOf(x.duration) >= 45);
  if (recent) lib = lib.slice(0, 40);
  if (lib.length < 2) return [];
  const fold = b => { while (b < 75) b *= 2; while (b >= 150) b /= 2; return b; };
  lib = lib.map(x => ({ x, b: fold(djInfo(x.id).bpm), s: secsOf(x.duration) })).sort((p, q) => p.b - q.b);
  const want = minutes * 60; let best = null;
  for (let i = 0; i < lib.length; i++) {   // fenêtre de tempos la plus serrée qui atteint la durée
    let tot = 0;
    for (let j = i; j < lib.length; j++) { tot += lib[j].s; if (tot >= want * 0.9) { const spread = lib[j].b - lib[i].b; if (!best || spread < best.spread) best = { i, j, spread }; break; } }
  }
  const pick = best ? lib.slice(best.i, best.j + 1) : lib;
  return pick.map(p => p.x);
}
async function cpMakeMixtape(list, title){
  if (!list.length) return toast('Pas assez de morceaux analysés pour une mixtape', 'err');
  if (MX.items.length && !(await askYes(`Remplacer les ${MX.items.length} morceaux de l’onglet Mixtape ?`, 'Ils seront remplacés par cette nouvelle sélection.', 'Remplacer'))) return;
  MX.items = list.map(x => ({ kind: 'h', id: x.id })); MX.tr = {}; MX.opts.title = title; MX.opts.order = 'tempo'; mxSave();
  show('mx'); toast(`${list.length} morceaux prêts : vérifie l'ordre puis clique sur « Créer la mixtape »`, 'ok');
}
// Exécute une demande. Renvoie false si ce n'en est pas une (la recherche en ligne prend alors le relais).
function cpRun(text){
  const p = cpParse(text);
  if (!p) {
    const hit = cpFind(text);   // simple recherche : on montre aussi ce que la bibliothèque contient déjà
    if (hit.length) cpShow('Déjà dans ta bibliothèque', '', hit.slice(0, 8)); else $('#cpsec').hidden = true;
    return false;
  }
  $('#url').value = '';
  if (p.kind === 'filter') {
    const r = cpFilter(p.f);
    cpShow(r.list.length ? `${r.list.length} titre${r.list.length > 1 ? 's' : ''} de ta bibliothèque` : 'Aucun titre ne correspond', r.note, r.list);
    show('main'); return true;
  }
  if (p.kind === 'mixtape') {
    const list = cpMixtapePick(p.minutes, p.recent);
    cpMakeMixtape(list, `Mixtape ${p.minutes} min`); return true;
  }
  const x = cpFind(p.q)[0];
  if (!x) { toast(`Je ne trouve pas « ${p.q} » dans ta bibliothèque`, 'err'); return true; }
  if (p.kind === 'play') { playFrom(x.id, 'orig'); toast(`Lecture : ${x.title}`); }
  if (p.kind === 'load') { show('dj'); djLoadSafe(p.deck, x.id); }
  if (p.kind === 'sep') {
    if (!state.separation || state.separation.state !== 'pret') { toast('Installe d’abord le module de séparation dans Paramètres', 'err'); show('set'); }
    else if (x.instru) toast(`« ${x.title} » est déjà séparé`);
    else api('/api/separate', { id: x.id }).then(s => { render(s); toast(`Séparation lancée : ${x.title}`, 'ok'); }).catch(e => toast(e.message, 'err'));
  }
  return true;
}
// Boutons d'une ligne de résultat
document.addEventListener('click', e => {
  const b = e.target.closest('[data-cp]'); if (!b) return;
  const id = b.closest('.cprow').dataset.id, k = b.dataset.cp;
  if (k === 'play') playFrom(id, 'orig');
  if (k === 'a' || k === 'b') { cmdClose(); show('dj'); djLoadSafe(k === 'a' ? 0 : 1, id); }
  if (k === 'set') setAdd(id);
});
$('#cpchips').onclick = e => { const b = e.target.closest('[data-chip]'); if (b) { $('#url').value = b.dataset.chip; add(b.dataset.chip); } };

/* --- Barre de commande (Ctrl + K) --- */
function cmdOpen(){ $('#cmddlg').classList.add('show'); $('#cmdq').value = ''; cmdRender(); setTimeout(() => $('#cmdq').focus(), 30); }
function cmdClose(){ $('#cmddlg').classList.remove('show'); $('#cmdq').blur(); }
function cmdRender(){
  const t = $('#cmdq').value, p = t.trim() ? cpParse(t) : null;
  let list = [];
  if (p && p.kind === 'filter') list = cpFilter(p.f).list; else if (p && p.q) list = cpFind(p.q); else if (t.trim()) list = cpFind(t);
  $('#cmdlist').innerHTML = list.slice(0, 7).map(cpRow).join('');
}
$('#cmdq').oninput = cmdRender;
$('#cmdq').onkeydown = e => {
  if (e.key === 'Escape') { cmdClose(); return; }
  if (e.key !== 'Enter') return;
  const t = $('#cmdq').value.trim(); if (!t) return;
  cmdClose();
  const p = cpParse(t);
  if (!p && !extract(t).length) { const hit = cpFind(t); if (hit.length && !$('#v-dj').hidden) { djLoadSafe(djMixTarget(), hit[0].id); return; } }   // dans le Mix : un titre seul se charge sur la platine libre
  if (!p) show('main');
  $('#url').value = t; add(t);
};
$('#cmddlg').addEventListener('mousedown', e => { if (e.target === $('#cmddlg')) cmdClose(); });
document.addEventListener('keydown', e => { if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') { e.preventDefault(); e.stopImmediatePropagation(); if ($('#cmddlg').classList.contains('show')) cmdClose(); else cmdOpen(); } }, true);

/* --- Ce que le copilote a remarqué (accueil) --- */
let copiKey = '';
function copiRender(){
  if (!state || $('#v-main').hidden) return;
  const lib = cpLib().filter(x => !x.fromMix), info = LSJ.get('djinfo', {});
  const key = JSON.stringify([lib.map(x => x.id + (x.instru ? 'i' : '')), Object.keys(info).length, SET.ids, state.separation && state.separation.state]);
  if (key === copiKey) return; copiKey = key;
  const out = [];
  // Doublons : même titre et même artiste
  const groups = {};
  // (deux fichiers du même nom se remplacent déjà : ici, même titre et même durée à 3 s près, publiés par des chaînes différentes)
  lib.forEach(x => { const k = cpNorm(x.title.replace(/[\(\[].*?[\)\]]/g, ' ')) + '|' + Math.round(secsOf(x.duration) / 3); (groups[k] = groups[k] || []).push(x); });
  const dup = Object.values(groups).filter(g => g.length > 1);
  if (dup.length) {
    const g = dup[0], keep = g.slice().sort((a, b) => (b.quality || 0) - (a.quality || 0))[0], drop = g.filter(x => x !== keep);
    out.push(`<div class="in"><span class="k w">DOUBLON${dup.length > 1 ? 'S' : ''}</span><span class="tx">Tu as ${g.length} fois « ${esc(keep.title)} »${dup.length > 1 ? `, et ${dup.length - 1} autre${dup.length > 2 ? 's' : ''} doublon${dup.length > 2 ? 's' : ''}` : ''}. Je garde la version en ${keep.quality || '?'} kbps.</span><button data-copi="dup" data-ids="${drop.map(x => x.id).join(',')}">Mettre ${drop.length > 1 ? 'les autres' : 'l’autre'} à la corbeille</button></div>`);
  }
  // Prêt à mixer : le plus grand groupe de tempos proches
  const an = lib.filter(x => (info[x.id] || {}).bpm).map(x => ({ x, b: info[x.id].bpm, s: secsOf(x.duration) })).sort((p, q) => p.b - q.b);
  let best = null;
  for (let i = 0; i < an.length; i++) { let j = i; while (j + 1 < an.length && an[j + 1].b <= an[i].b * 1.08) j++; if (!best || j - i > best.j - best.i) best = { i, j }; }
  if (best && best.j - best.i >= 3) {
    const g = an.slice(best.i, best.j + 1), mins = Math.round(g.reduce((a, p) => a + p.s, 0) / 60);
    out.push(`<div class="in"><span class="k g">PRÊT À MIXER</span><span class="tx">${g.length} titres entre ${Math.round(g[0].b)} et ${Math.round(g[g.length - 1].b)} BPM : de quoi faire environ ${mins} minutes de mixtape enchaînée.</span><button class="pri" data-copi="mix" data-ids="${g.map(p => p.x.id).join(',')}">Préparer la mixtape</button></div>`);
  }
  // Liste de soirée sans version instrumentale
  const noStem = SET.ids.map(byId).filter(x => x && x.exists && !x.instru);
  if (noStem.length && state.separation && state.separation.state === 'pret')
    out.push(`<div class="in"><span class="k v">VOIX ET INSTRU</span><span class="tx">${noStem.length} titre${noStem.length > 1 ? 's' : ''} de ta liste de soirée n'${noStem.length > 1 ? 'ont' : 'a'} pas encore de version instrumentale.</span><button data-copi="sep" data-ids="${noStem.map(x => x.id).join(',')}">${noStem.length > 1 ? 'Les séparer' : 'Le séparer'}</button></div>`);
  // Analyse en cours
  const todo = lib.filter(x => !(info[x.id] || {}).v && !LSJ.get('anaskip', {})[x.id]).length;
  if (todo) out.push(`<div class="in"><span class="k n">ANALYSE</span><span class="tx">Tempo et tonalité : ${lib.length - todo} titre${lib.length - todo > 1 ? 's' : ''} sur ${lib.length}. Les suggestions s'affinent au fur et à mesure.</span><div class="bar"><i style="width:${Math.round((lib.length - todo) * 100 / Math.max(1, lib.length))}%"></i></div></div>`);
  $('#copibox').innerHTML = out.join('') || `<div class="in"><span class="tx" style="color:var(--muted)">${lib.length ? 'Rien à signaler pour l’instant.' : 'Ajoute quelques morceaux : je te signalerai les doublons, les titres qui s’enchaînent bien et de quoi faire une mixtape.'}</span></div>`;
}
$('#copibox').addEventListener('click', async e => {
  const b = e.target.closest('[data-copi]'); if (!b) return;
  const ids = b.dataset.ids.split(',').filter(Boolean), k = b.dataset.copi;
  if (k === 'mix') cpMakeMixtape(ids.map(byId).filter(Boolean), 'Mixtape du ' + new Date().toLocaleDateString('fr-FR'));
  if (k === 'dup') { if (!(await askYes(`Envoyer ${ids.length} fichier${ids.length > 1 ? 's' : ''} en double à la corbeille ?`, 'Tu pourras les récupérer dans la corbeille de Windows.', 'Mettre à la corbeille', true))) return; for (const id of ids) { try { render(await api('/api/delete', { id })); } catch(err){ toast(err.message, 'err'); } } toast('Doublon retiré', 'ok'); }
  if (k === 'sep') { for (const id of ids) { try { render(await api('/api/separate', { id })); } catch(err){ toast(err.message, 'err'); } } toast('Séparation lancée', 'ok'); }
  copiKey = '';
});
setInterval(copiRender, 1500);

/* --- Copilote du Mix : la suite conseillée --- */
let cpmKey = '';
function cpMixRender(){
  if (!state || $('#v-dj').hidden) return;
  const SP = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z"/></svg>';
  const on = DJ.d.filter(d => d.id && !d.el.paused);
  let html, key;
  if (DJ.mix) { const pl = DJ.mix.plan; key = 'mix' + (pl ? pl.type : ''); html = `<b class="h">${SP}Copilote</b><span>${pl ? `Smart Mix en cours : <b>${pl.label}</b> (${esc(pl.why)}).` : 'Enchaînement en cours.'}</span>`; }
  else if (on.length !== 1) { key = 'idle' + on.length; html = `<b class="h">${SP}Copilote</b><span>${on.length ? 'Les deux platines jouent.' : 'Lance un morceau : je te proposerai la suite et le bon type d’enchaînement.'}</span>`; }
  else {
    const d = on[0], o = DJ.d[1 - d.i], x = byId(d.id);
    if (o.id && o.id !== d.id) {
      const y = byId(o.id), ok = d.bpm && o.bpm;
      let r = ok ? o.bpm / d.bpm : 1; [2, 0.5].forEach(k => { if (Math.abs(r * k - 1) < Math.abs(r - 1)) r *= k; });
      const gap = Math.abs(r - 1) * 100, kOk = d.key && o.key && d.key.cam && o.key.cam ? djKeyOk(d.key, o.key) : null;
      const pl = DJ.smart && ok ? djFitPlan(d, djSmartPlan(d, o)) : null;
      key = ['pair', d.id, o.id, Math.round(gap * 10), kOk, pl ? pl.type : '', DJ.auto].join();
      const txt = !ok ? `« ${esc(y ? y.title : '')} » est en cours d'analyse.`
        : gap <= 8 ? `« ${esc(y.title)} » s'enchaîne bien : ${fr1(gap)} % d'écart de tempo${kOk === true ? `, tonalités compatibles (${d.key.cam} vers ${o.key.cam})` : kOk === false ? `, mais tonalités éloignées (${d.key.cam} et ${o.key.cam}) : fais un enchaînement court` : ''}. Fondu calé conseillé.`
        : `« ${esc(y.title)} » a ${fr1(gap)} % d'écart de tempo avec la platine ${d.L} : le calage n'est pas possible, préfère une coupure ou un effet (frein, écho) avant de le lancer.`;
      html = `<b class="h">${SP}Copilote</b><span>${txt}${pl ? `<span class="smartl">${SP}Smart Mix fera : <b>${pl.label}</b>${pl.bars ? ` sur ${pl.bars} mesures` : ''}${DJ.auto ? ', calé sur une phrase juste avant la fin du morceau' : ''}.</span>` : ''}</span><div class="acts">${ok && (gap <= 8 || pl) ? `<button class="pri" data-cpm="mix">Enchaîner vers ${o.L}${pl ? ' (Smart)' : ''}</button>` : ''}<button data-cpm="other" data-deck="${o.i}" data-cur="${d.id}">Proposer autre chose</button></div>`;
    } else {
      // Prochain de la liste de soirée en tête, puis les meilleurs titres de la bibliothèque
      const i0 = SET.ids.indexOf(d.id), fromSet = i0 >= 0 ? SET.ids.slice(i0 + 1).find(id => !SET.played.has(id) && byId(id)) : SET.ids.find(id => !SET.played.has(id) && id !== d.id && byId(id));
      if (!DJ.cpSkip || DJ.cpSkip.for !== d.id) DJ.cpSkip = { for: d.id, ids: [] };
      const sk = DJ.cpSkip.ids, all = djNextCands(d.id, 6, sk);
      const list = (fromSet && !sk.includes(fromSet) ? [{ id: fromSet, set: true, why: ['prochain de ta liste de soirée'] }] : []).concat(all.filter(c => c.id !== fromSet)).slice(0, 3);
      const cur = djInfo(d.id) || {};
      key = ['sug', d.id, DJ.eDir, cur.e, list.map(c => c.id + c.why.join()).join()].join('|');
      const ED = [[-1, '↘ Calmer'], [0, '= Garder'], [1, '↗ Monter']];
      html = `<b class="h">${SP}Prochain titre idéal</b>
        <div class="cpe"><span>Énergie${cur.e ? ` (en cours : ${cur.e}/10)` : ''}</span><div class="seg mini">${ED.map(([v, t]) => `<button type="button" data-cpe="${v}" class="${DJ.eDir === v ? 'on' : ''}">${t}</button>`).join('')}</div></div>`
        + (list.length ? `<div class="cpl">${list.map((c, k) => { const y = byId(c.id); return `<div class="cpi${k ? '' : ' best'}"><div class="m"><b>${esc(y.title)}</b><small>${esc(c.why.join(' · ') || y.uploader)}</small></div><button class="${k ? '' : 'pri'}" data-cpm="load" data-deck="${o.i}" data-id="${c.id}">Sur ${o.L}</button></div>`; }).join('')}</div>
          <div class="acts"><button data-cpm="more" data-cur="${d.id}" data-ids="${list.map(c => c.id).join(',')}">Autres idées</button></div>`
        : `<span>Aucun autre morceau disponible pour la suite.</span>`);
    }
  }
  if (key === cpmKey) return; cpmKey = key; $('#cpmix').innerHTML = html;
}
$('#cpmix').addEventListener('click', e => {
  const eb = e.target.closest('[data-cpe]');
  if (eb) { DJ.eDir = +eb.dataset.cpe; LSJ.set('djedir', DJ.eDir); SET.pick = null; cpmKey = ''; cpMixRender(); return; }
  const b = e.target.closest('[data-cpm]'); if (!b) return;
  if (b.dataset.cpm === 'mix') djAutoMix();
  if (b.dataset.cpm === 'load') djLoadSafe(+b.dataset.deck, b.dataset.id);
  if (b.dataset.cpm === 'more') {   // écarte les 3 propositions affichées
    const ids = b.dataset.ids.split(',').filter(Boolean);
    if (!DJ.cpSkip || DJ.cpSkip.for !== b.dataset.cur) DJ.cpSkip = { for: b.dataset.cur, ids: [] };
    DJ.cpSkip.ids.push(...ids);
    if (!djNextCands(b.dataset.cur, 1, DJ.cpSkip.ids).length) { DJ.cpSkip.ids = []; toast('Plus d’autres idées : je repars du début'); }
  }
  if (b.dataset.cpm === 'other') {   // écarte la proposition actuelle et en charge une autre
    const d = DJ.d[+b.dataset.deck], skip = d.id || (SET.pick && SET.pick.id);
    if (skip) SET.played.add(skip);
    SET.pick = null; const nid = autoNextId(b.dataset.cur);
    if (skip) SET.played.delete(skip);
    if (nid && nid !== skip) djLoad(d.i, nid); else toast('Pas d’autre morceau compatible', 'err');
  }
  cpmKey = '';
});
setInterval(cpMixRender, 700);

/* --- Barre latérale : playlists suivies, téléphone --- */
let sideKey = '';
function sideRender(s){
  const f = s.follows || [], k = JSON.stringify([f, s.remoteOn]); if (k === sideKey) return; sideKey = k;
  $('#sidepl').hidden = !f.length;
  $('#sidepl').innerHTML = `<span class="t">PLAYLISTS SUIVIES</span>` + f.slice(0, 6).map(x => `<div class="r"><span>${esc(x.title)}</span><em>${x.count}</em></div>`).join('');
  $('#sidetel').classList.toggle('on', !!s.remoteOn);
  $('#sidetelt').textContent = s.remoteOn ? 'Télécommande active' : 'Téléphone';
}
$('#sidetel').onclick = () => $('#telbtn').click();

/* --- Notifications de fin --- */
let known = null;
function notifyDone(s){
  const ids = new Set((s.history || []).map(x => x.id));
  if (known) for (const x of s.history || []) if (!known.has(x.id) && !x.fromMix && x.uploader !== 'Mixtape YT MP3') toast('✓ ' + x.title, 'ok');
  known = ids;
}

/* --- Connexion au moteur : détection d'arrêt et relance --- */
let down = false;
function setDown(v){
  if (v && updatePlanned && !updating) { showUpdating(state && state.update ? state.update.latest : ''); return; }
  if (updating) return;
  if (v === down) return;
  down = v;
  $('#down').classList.toggle('show', v);
  if (!v) toast('YT MP3 est de nouveau connecté', 'ok');
}
$('#relaunch').onclick = () => {
  $('#downMsg').textContent = 'Relance en cours… Si Windows demande l\'autorisation d\'ouvrir YT MP3, accepte.';
  location.href = 'ytmp3://relancer';
};
async function poll(){
  try { const s = await api('/api/state'); setDown(false); notifyDone(s); render(s); } catch {}
  setTimeout(poll, down ? 1500 : 900);
}
poll();
window.addEventListener('pagehide', () => { try { navigator.sendBeacon('/api/bye'); } catch {} });
</script>
</body>
</html>
'@

# ---------- Page de la télécommande (téléphone) ----------
$TelHtml = @'
<!doctype html>
<html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="theme-color" content="#0b0c10"><title>YT MP3 · Télécommande</title>
<link rel="icon" type="image/png" href="/icon.png"><link rel="apple-touch-icon" href="/apple-touch-icon.png">
<style>
:root{--bg:#0c0b10;--panel:#16141c;--panel2:#1e1b26;--line:#2b2835;--text:#f2f0f5;--muted:#a09cab;--a:#ff4d79;--b:#9b7bff;--ok:#34d399;--err:#f87171}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;background:var(--bg);color:var(--text);font:15px/1.35 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;overscroll-behavior:none}
button{font:inherit;color:inherit;border:0;background:none;cursor:pointer}
header{position:sticky;top:0;z-index:5;display:flex;align-items:center;gap:10px;padding:12px 14px calc(10px);background:#0b0c10ee;backdrop-filter:blur(10px);border-bottom:1px solid var(--line)}
header b{font-size:16px}header .sp{flex:1}
.dot{width:9px;height:9px;border-radius:50%;background:var(--err)}.dot.on{background:var(--ok);box-shadow:0 0 8px var(--ok)}
main{padding:12px 12px 90px}
.view{display:none}.view.on{display:block}
nav{position:fixed;left:0;right:0;bottom:0;display:flex;background:#101217f2;border-top:1px solid var(--line);padding-bottom:env(safe-area-inset-bottom);z-index:5}
nav button{flex:1;padding:12px 4px 10px;font-size:12px;color:var(--muted);display:flex;flex-direction:column;align-items:center;gap:3px}
nav button.on{color:#fff}nav svg{width:22px;height:22px}
.deck{background:var(--panel);border:1px solid var(--line);border-radius:16px;padding:12px;margin-bottom:12px;--dc:var(--a)}
.deck.b{--dc:var(--b)}.deck.on{border-color:color-mix(in srgb,var(--dc) 55%,var(--line))}
.dh{display:flex;gap:10px;align-items:center}
.cv{width:52px;height:52px;border-radius:10px;background:var(--panel2) center/cover;flex:none;position:relative}
.cv i{position:absolute;left:-5px;top:-5px;width:20px;height:20px;border-radius:6px;background:var(--dc);font-style:normal;font-weight:800;font-size:11px;display:grid;place-items:center}
.mt{flex:1;min-width:0}.mt .t{font-weight:700;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.mt .s{color:var(--muted);font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.bpm{text-align:right;font-variant-numeric:tabular-nums}.bpm b{font-size:18px;display:block}.bpm small{color:var(--muted);font-size:11px}
.bar{height:5px;border-radius:5px;background:#252832;margin:10px 0 4px;overflow:hidden}.bar i{display:block;height:100%;background:var(--dc);width:0}
.tm{display:flex;justify-content:space-between;color:var(--muted);font-size:12px;font-variant-numeric:tabular-nums}
.btns{display:grid;grid-template-columns:1fr 1.4fr 1fr;gap:8px;margin-top:10px}
.bt{height:50px;border-radius:12px;background:var(--panel2);border:1px solid var(--line);font-weight:800;letter-spacing:.5px}
.bt.play{background:var(--dc);border-color:transparent;font-size:20px}.bt.cue{color:#fbbf24}.bt.sync.on{background:#0ea5e9;border-color:transparent}
.row{display:flex;align-items:center;gap:10px;margin-top:10px;color:var(--muted);font-size:12px}
input[type=range]{-webkit-appearance:none;appearance:none;width:100%;height:6px;border-radius:6px;background:#2b303c;outline:0}
input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:26px;height:26px;border-radius:50%;background:#fff;box-shadow:0 0 0 4px #ffffff22}
.xf{background:var(--panel);border:1px solid var(--line);border-radius:16px;padding:14px}
.xf .lab{display:flex;justify-content:space-between;font-weight:800;font-size:13px;margin-bottom:10px}.xf .lab b:first-child{color:var(--a)}.xf .lab b:last-child{color:var(--b)}
#xf{height:10px;background:linear-gradient(90deg,var(--a),var(--b))}
#xf::-webkit-slider-thumb{width:34px;height:34px;border-radius:8px}
.acts{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-top:12px}
.go{height:50px;border-radius:12px;background:linear-gradient(90deg,var(--a),var(--b));font-weight:800}
.ghost{height:50px;border-radius:12px;background:var(--panel2);border:1px solid var(--line);font-weight:700}
.ghost.on{background:#22c55e;color:#0b0c10;border-color:transparent}
.seg{display:flex;background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:4px;margin-bottom:12px}
.seg button{flex:1;height:40px;border-radius:9px;font-weight:800;color:var(--muted)}.seg button.on{background:var(--panel2);color:#fff}
.seg button.on[data-d="0"]{color:var(--a)}.seg button.on[data-d="1"]{color:var(--b)}
h3{font-size:12px;letter-spacing:1.5px;color:var(--muted);margin:16px 2px 8px}
.pads{display:grid;grid-template-columns:repeat(4,1fr);gap:9px}
.pad{height:72px;border-radius:12px;font-weight:800;font-size:11.5px;color:#d4d6dd;padding:4px;user-select:none;-webkit-user-select:none;touch-action:none;position:relative;overflow:hidden;
  background:radial-gradient(120% 90% at 50% 15%,#3a3e48,#23262d 60%,#1b1d23);box-shadow:inset 0 1px 0 #ffffff1c,inset 0 -4px 0 #0006,0 3px 0 #0b0c10,0 5px 10px #0008}
.pad::before{content:'';position:absolute;left:10px;right:10px;top:6px;height:3px;border-radius:2px;background:var(--pc);opacity:.6}
.pad.on{transform:translateY(2px);color:#0b0c10;background:radial-gradient(120% 90% at 50% 15%,color-mix(in srgb,var(--pc) 75%,#fff),var(--pc) 70%);box-shadow:0 0 18px color-mix(in srgb,var(--pc) 60%,transparent)}
.search{display:flex;gap:8px;margin-bottom:10px}
.search input{flex:1;height:46px;border-radius:12px;border:1px solid var(--line);background:var(--panel);color:var(--text);padding:0 14px;font:inherit;font-size:16px}
.it{display:flex;align-items:center;gap:10px;padding:9px 4px;border-bottom:1px solid var(--line)}
.it .mt .s{font-size:12px}
.it button{width:42px;height:38px;border-radius:10px;background:var(--panel2);border:1px solid var(--line);font-weight:800}
.it button.a{color:var(--a)}.it button.b{color:var(--b)}
.toast{position:fixed;left:50%;bottom:86px;transform:translateX(-50%);background:#1f232c;border:1px solid var(--line);padding:10px 16px;border-radius:12px;font-size:14px;z-index:9;max-width:90vw;text-align:center;box-shadow:0 8px 24px #000a}
.off{position:fixed;inset:0;background:#0b0c10f0;display:none;place-items:center;text-align:center;padding:30px;z-index:20;color:var(--muted)}.off.on{display:grid}
.off b{color:#fff;font-size:18px;display:block;margin-bottom:8px}
</style></head><body>
<header><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="#ff4d79" stroke-width="2" stroke-linecap="round"><circle cx="7" cy="12" r="4.5"/><circle cx="17" cy="12" r="4.5"/></svg><b>YT MP3</b><span style="color:var(--muted);font-size:13px">télécommande</span><div class="sp"></div><span class="dot" id="dot"></span></header>
<main>
  <section class="view on" id="v-decks"><div id="decks"></div>
    <div class="xf"><div class="lab"><b>A</b><span style="color:var(--muted);font-weight:600">CROSSFADER</span><b>B</b></div><input type="range" id="xf" min="0" max="1000" value="500">
      <div class="acts"><button class="go" id="mix">Enchaîner</button><button class="ghost" id="auto">Auto-DJ</button></div></div>
  </section>
  <section class="view" id="v-pads">
    <div class="seg" id="pdeck"><button data-d="0" class="on">PLATINE A</button><button data-d="1">PLATINE B</button></div>
    <h3>EFFETS · APPUIE ET MAINTIENS</h3><div class="pads" id="fxpads"></div>
    <h3>SAMPLER · SUR LA PLATINE CHOISIE</h3><div class="pads" id="smppads"></div>
  </section>
  <section class="view" id="v-lib">
    <div class="search"><input id="q" placeholder="Chercher un morceau…" autocomplete="off"></div>
    <div id="lib"></div>
  </section>
</main>
<nav><button class="on" data-v="decks"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="7" cy="12" r="4.5"/><circle cx="17" cy="12" r="4.5"/></svg>Platines</button>
<button data-v="pads"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="3" width="7" height="7" rx="1.5"/><rect x="3" y="14" width="7" height="7" rx="1.5"/><rect x="14" y="14" width="7" height="7" rx="1.5"/></svg>Pads</button>
<button data-v="lib"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg>Morceaux</button></nav>
<div class="off" id="off"><div><b>YT MP3 ne répond pas</b>Vérifie que l'onglet Mix est ouvert sur le PC et que ton téléphone est sur le même Wi-Fi.</div></div>
<script>
const K = new URLSearchParams(location.search).get('k') || '';
const $ = s => document.querySelector(s);
const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const fmt = t => !isFinite(t) || t < 0 ? '0:00' : Math.floor(t / 60) + ':' + String(Math.floor(t % 60)).padStart(2, '0');
let S = {}, LIB = [], libKey = '', pd = 0, lastMsg = null, fails = 0;
function cmd(o){ return fetch('/tel/api/cmd?k=' + K, { method: 'POST', body: JSON.stringify(o) }).catch(() => {}); }
function toast(t){ const e = document.createElement('div'); e.className = 'toast'; e.textContent = t; document.body.appendChild(e); setTimeout(() => e.remove(), 2600); }
function deckHtml(d, i){
  const L = i ? 'B' : 'A';
  return `<div class="deck ${i ? 'b' : ''} ${d.playing ? 'on' : ''}"><div class="dh"><div class="cv" style="${d.cover ? `background-image:url('${esc(d.cover)}')` : ''}"><i>${L}</i></div>
    <div class="mt"><div class="t">${esc(d.title || 'Platine ' + L + ' vide')}</div><div class="s">${esc(d.artist || 'Charge un morceau depuis l’onglet Morceaux')}</div></div>
    <div class="bpm"><b>${d.bpm ? d.bpm.toFixed(1) : '--'}</b><small>BPM${d.key ? ' · ' + esc(d.key) : ''}</small></div></div>
    <div class="bar"><i style="width:${d.dur ? Math.min(100, d.cur / d.dur * 100) : 0}%"></i></div>
    <div class="tm"><span>${fmt(d.cur)}</span><span>-${fmt((d.dur || 0) - (d.cur || 0))}</span></div>
    <div class="btns"><button class="bt cue" data-c="cue" data-d="${i}">CUE</button><button class="bt play" data-c="play" data-d="${i}">${d.playing ? '❚❚' : '▶'}</button><button class="bt sync ${d.sync ? 'on' : ''}" data-c="sync" data-d="${i}">SYNC</button></div>
    <div class="row">VOL<input type="range" min="0" max="100" value="${Math.round((d.vol ?? 1) * 100)}" data-vol="${i}"></div></div>`;
}
let dkKey = '';
function render(){
  const ds = S.decks || [];
  const k = JSON.stringify(ds.map(d => [d.id, d.title, d.playing, d.sync, d.bpm && d.bpm.toFixed(1), d.key, Math.round(d.vol * 100)]));
  if (k !== dkKey && !document.querySelector('[data-vol]:active')) { dkKey = k; $('#decks').innerHTML = ds.map(deckHtml).join(''); }
  ds.forEach((d, i) => { const dk = $('#decks').children[i]; if (!dk) return; dk.querySelector('.bar i').style.width = (d.dur ? Math.min(100, d.cur / d.dur * 100) : 0) + '%'; const t = dk.querySelectorAll('.tm span'); t[0].textContent = fmt(d.cur); t[1].textContent = '-' + fmt((d.dur || 0) - (d.cur || 0)); });
  if (document.activeElement !== $('#xf') && S.xf != null) $('#xf').value = Math.round(S.xf * 1000);
  $('#mix').textContent = S.mix ? 'Arrêter l’enchaînement' : (S.next ? `Enchaîner vers ${S.next}` : 'Enchaîner');
  $('#auto').classList.toggle('on', !!S.auto); $('#auto').textContent = S.auto ? 'Auto-DJ activé' : 'Auto-DJ';
  const fx = S.fx || [], smp = S.smp || [], dd = (S.decks || [])[pd] || {};
  const fk = JSON.stringify([fx, pd]); if ($('#fxpads').dataset.k !== fk) { $('#fxpads').dataset.k = fk; $('#fxpads').innerHTML = fx.map(f => `<button class="pad" data-fx="${f.k}" style="--pc:${f.c}">${esc(f.t)}</button>`).join(''); }
  const sk = JSON.stringify([smp, pd]); if ($('#smppads').dataset.k !== sk) { $('#smppads').dataset.k = sk; $('#smppads').innerHTML = smp.map((x, i) => `<button class="pad ${(Array.isArray(x.on) ? x.on[pd] : x.on) ? 'on' : ''}" data-smp="${esc(x.id)}" style="--pc:${x.c}">${esc(x.label.toUpperCase())}</button>`).join(''); }
  if (S.msg) { if (lastMsg !== null && S.msg.n !== lastMsg && S.msg.text) toast(S.msg.text); lastMsg = S.msg.n; }
}
async function poll(){
  try {
    const r = await fetch('/tel/api/state?k=' + K, { cache: 'no-store' });
    if (r.status === 403) { $('#off').innerHTML = '<div><b>Lien invalide</b>Rescanne le QR code affiché dans YT MP3.</div>'; $('#off').classList.add('on'); return; }
    S = await r.json(); fails = 0;
    const live = S.t && Date.now() - S.t < 6000;
    $('#dot').classList.toggle('on', !!live); $('#off').classList.toggle('on', !live);
    render();
    if (S.libv && S.libv !== libKey) { libKey = S.libv; LIB = await (await fetch('/tel/api/lib?k=' + K, { cache: 'no-store' })).json(); renderLib(); }
  } catch { if (++fails > 3) { $('#dot').classList.remove('on'); $('#off').classList.add('on'); } }
  setTimeout(poll, 600);
}
function renderLib(){
  const q = $('#q').value.trim().toLowerCase();
  const rows = LIB.filter(x => !q || (x.t + ' ' + x.a).toLowerCase().includes(q)).slice(0, 200);
  $('#lib').innerHTML = rows.map(x => `<div class="it"><div class="mt"><div class="t">${esc(x.t)}</div><div class="s">${esc(x.a)}${x.bpm ? ' · ' + x.bpm.toFixed(1) + ' BPM' : ''}${x.key ? ' · ' + esc(x.key) : ''}</div></div>
    <button class="a" data-load="0" data-id="${esc(x.id)}">A</button><button class="b" data-load="1" data-id="${esc(x.id)}">B</button></div>`).join('') || '<p style="color:var(--muted);text-align:center;padding:30px">Aucun morceau</p>';
}
$('#q').oninput = renderLib;
document.querySelector('nav').onclick = e => { const b = e.target.closest('button'); if (!b) return; document.querySelectorAll('nav button').forEach(x => x.classList.toggle('on', x === b)); document.querySelectorAll('.view').forEach(v => v.classList.toggle('on', v.id === 'v-' + b.dataset.v)); };
$('#decks').addEventListener('click', e => { const b = e.target.closest('[data-c]'); if (b) { cmd({ c: b.dataset.c, d: +b.dataset.d }); if (navigator.vibrate) navigator.vibrate(15); } });
$('#decks').addEventListener('change', e => { const r = e.target.closest('[data-vol]'); if (r) cmd({ c: 'vol', d: +r.dataset.vol, v: +r.value }); });
let xfT = 0; $('#xf').oninput = e => { const now = Date.now(); if (now - xfT > 80) { xfT = now; cmd({ c: 'xf', v: +e.target.value }); } };
$('#xf').onchange = e => cmd({ c: 'xf', v: +e.target.value });
$('#mix').onclick = () => cmd({ c: 'mix' }); $('#auto').onclick = () => cmd({ c: 'auto' });
$('#pdeck').onclick = e => { const b = e.target.closest('button'); if (!b) return; pd = +b.dataset.d; document.querySelectorAll('#pdeck button').forEach(x => x.classList.toggle('on', x === b)); $('#fxpads').dataset.k = ''; render(); };
const held = new Set();
$('#fxpads').addEventListener('pointerdown', e => { const b = e.target.closest('[data-fx]'); if (!b) return; e.preventDefault(); b.setPointerCapture(e.pointerId); b.classList.add('on'); held.add(b); cmd({ c: 'fxdown', d: pd, k: b.dataset.fx }); if (navigator.vibrate) navigator.vibrate(12); });
const fxUp = e => { const b = e.target.closest('[data-fx]'); if (!b || !held.has(b)) return; held.delete(b); b.classList.remove('on'); cmd({ c: 'fxup', d: pd, k: b.dataset.fx }); };
['pointerup', 'pointercancel', 'lostpointercapture'].forEach(t => $('#fxpads').addEventListener(t, fxUp));
setInterval(() => held.forEach(b => cmd({ c: 'fxhold', d: pd, k: b.dataset.fx })), 2000);
$('#smppads').addEventListener('pointerdown', e => { const b = e.target.closest('[data-smp]'); if (!b) return; e.preventDefault(); cmd({ c: 'smp', id: b.dataset.smp, d: pd }); if (navigator.vibrate) navigator.vibrate(12); });
$('#lib').addEventListener('click', e => { const b = e.target.closest('[data-load]'); if (!b) return; cmd({ c: 'load', d: +b.dataset.load, id: b.dataset.id }); b.style.background = b.dataset.load === '0' ? '#ff4d79' : '#9b7bff'; setTimeout(() => { b.style.background = ''; }, 600); });
document.addEventListener('contextmenu', e => e.preventDefault());
poll();
</script></body></html>
'@

# =====================================================================
#  Installation / mise à jour des outils (en arrière-plan)
# =====================================================================
$script:setupJob   = $null
$script:setupError = ''

function Start-Setup {
    $script:setupError = ''
    $script:setupJob = Start-Job -ArgumentList $Bin -ScriptBlock {
        param($Bin)
        $ErrorActionPreference = 'Continue'
        function Get-Zip($url, $name, $exe) {
            $zip = Join-Path $Bin "$name.zip"
            $tmp = Join-Path $Bin "$name-tmp"
            & curl.exe -L --fail -s -o $zip $url
            if ($LASTEXITCODE -ne 0) { throw "Téléchargement de $name impossible." }
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
            [void](New-Item -ItemType Directory -Path $tmp)
            & tar.exe -xf $zip -C $tmp
            if ($LASTEXITCODE -ne 0) { throw "Extraction de $name impossible." }
            Get-ChildItem -LiteralPath $tmp -Recurse -Filter $exe | Move-Item -Destination $Bin -Force
            Remove-Item -LiteralPath $tmp -Recurse -Force
            Remove-Item -LiteralPath $zip -Force
        }

        $y = Join-Path $Bin 'yt-dlp.exe'
        # Version "nightly" : la plus réactive face aux changements de YouTube
        if (Test-Path -LiteralPath $y) { & $y --update-to nightly | Out-Null }
        else {
            & curl.exe -L --fail -s -o "$y.part" 'https://github.com/yt-dlp/yt-dlp-nightly-builds/releases/latest/download/yt-dlp.exe'
            if ($LASTEXITCODE -ne 0) { throw 'Téléchargement de yt-dlp impossible.' }
            Move-Item -LiteralPath "$y.part" -Destination $y -Force
        }
        if (-not (Test-Path -LiteralPath (Join-Path $Bin 'deno.exe'))) {
            Get-Zip 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip' 'deno' 'deno.exe'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $Bin 'ffmpeg.exe'))) {
            Get-Zip 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' 'ffmpeg' 'ff*.exe'
        }
        try { (& $y --version | Select-Object -First 1) | Set-Content -LiteralPath (Join-Path $Bin 'data\version.txt') -Encoding UTF8 } catch {}
    }
}

function Get-Version {
    if (Test-Path -LiteralPath $VersionFile) { try { $v = (Get-Content -LiteralPath $VersionFile -Raw).Trim(); if ($v -match '^\d{4}\.') { return $v } } catch {} }
    return ''
}

function Get-SetupState {
    $tools = (Test-Path -LiteralPath $YtDlp) -and (Test-Path -LiteralPath $Ffmpeg) -and (Test-Path -LiteralPath $Deno)
    $job = $script:setupJob
    if ($job -and $job.State -eq 'Running') { if ($tools) { return 'maj' } else { return 'installation' } }
    if ($tools) { return 'pret' }
    if ($job -and $job.State -eq 'Failed' -and -not $script:setupError) {
        try { $script:setupError = $job.ChildJobs[0].JobStateInfo.Reason.Message } catch {}
        if (-not $script:setupError) { $script:setupError = 'Vérifie ta connexion Internet.' }
    }
    return 'erreur'
}

function Get-SetupMb {
    $total = 0
    foreach ($f in @("$YtDlp.part", (Join-Path $Bin 'deno.zip'), (Join-Path $Bin 'ffmpeg.zip'))) {
        if (Test-Path -LiteralPath $f) { $total += (Get-Item -LiteralPath $f).Length }
    }
    foreach ($f in @($YtDlp, $Deno, $Ffmpeg, (Join-Path $Bin 'ffprobe.exe'))) {
        if (Test-Path -LiteralPath $f) { $total += (Get-Item -LiteralPath $f).Length }
    }
    return [math]::Round($total / 1MB)
}

# =====================================================================
#  Historique
# =====================================================================
$history = New-Object System.Collections.ArrayList
if (Test-Path -LiteralPath $HistFile) {
    try {
        $arr = Get-Content -LiteralPath $HistFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($h in @($arr)) { if ($h) { [void]$history.Add($h) } }
    } catch {}
}
function Save-History {
    ConvertTo-Json -InputObject @($history) -Depth 4 | Set-Content -LiteralPath $HistFile -Encoding UTF8
}
function Find-Hist($id) { foreach ($h in $history) { if ($h.id -eq $id) { return $h } }; return $null }
function Get-HistPath($h) {
    if ($h.path) { return [string]$h.path }
    return (Join-Path $DefaultOut $h.file)   # anciennes entrées
}

# =====================================================================
#  File d'attente et téléchargements
# =====================================================================
$queue = New-Object System.Collections.ArrayList
$script:proc    = $null
$script:current = $null
$script:logFile = $null
$Inv = [Globalization.CultureInfo]::InvariantCulture
# Tentative 1 : clients par défaut, puis clients alternatifs si YouTube bloque (403)
$Clients = @('', 'youtube:player_client=tv,web_embedded', 'youtube:player_client=android_vr,web_safari')

function Find-Queue($id) { foreach ($q in $queue) { if ($q.id -eq $id) { return $q } }; return $null }
function Quote([string]$s) { '"' + ($s -replace '"', '\"') + '"' }

function Read-Shared([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $fs = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd()
        $sr.Close()
        return ($txt -split "`r?`n")
    } catch { return @() }
}

# Débit MP3 minimal pour conserver toute la qualité de la source (au-delà, le fichier grossit pour rien)
function Get-Target([string]$abr, [string]$codec) {
    $a = 0.0
    if (-not [double]::TryParse($abr, [Globalization.NumberStyles]::Float, $Inv, [ref]$a) -or $a -le 0) { return 192 }
    $factor = 1.15                                   # AAC -> MP3
    if ($codec -match 'opus|vorbis') { $factor = 1.35 } # Opus est plus efficace que le MP3
    $need = $a * $factor
    foreach ($b in @(128, 160, 192, 256, 320)) { if ($b -ge $need) { return $b } }
    return 320
}
# Nettoyage « Meryl - Zoukamine Freestyle (Clip Officiel) [4K] » -> artiste + titre propres
$Junk = '(?i)\s*[\(\[\{][^\)\]\}]*\b(clip|officiel|officielle|official|vid[eé]o|audio|lyrics?|paroles|visuali[sz]er|hd|hq|4k|8k|1080p|720p|remaster(ed)?|explicit|music video|full album|mv)\b[^\)\]\}]*[\)\]\}]'
# Mention finale, avec ou sans séparateur : « … - Clip Officiel », « … " CLIP OFFICIEL », « … | Lyrics »
$JunkTail = '(?i)[\s\|/\p{Pd}]*\b(clip officiel|clip vid[eé]o officiel(le)?|official (music )?video|official clip|vid[eé]o officielle|audio officiel|official audio|lyrics?|paroles|visuali[sz]er)\s*$'
# Tous les tirets possibles (-, ‐, ‑, –, —, −…) comme séparateur « Artiste - Titre »
$Dash = '[\p{Pd}\u2212]'
function Clear-Text([string]$t) {
    $t = $t -replace $Junk, '' -replace $JunkTail, '' -replace '\s{2,}', ' '
    return $t.Trim().Trim('-', '|', '–', '—', ' ')
}
function Get-CleanMeta([string]$title, [string]$uploader, [string]$artist, [string]$track) {
    if ($artist -eq 'NA') { $artist = '' }
    if ($track -eq 'NA') { $track = '' }
    $artist = ($artist -split ',')[0].Trim()
    if ($artist -and $track) { return @($artist, (Clear-Text $track)) }
    $t = Clear-Text $title
    # « Artiste 1 - Artiste 2 - Artiste 3 " Titre " » : titre entre guillemets, artistes avant
    $q = [regex]::Match($t, '^(?<a>[^"“«]+?)\s*["“«]\s*(?<t>[^"”»]+?)\s*["”»]\s*$')
    if ($q.Success) {
        $arts = ($q.Groups['a'].Value -split "\s+$Dash\s+|\s*&\s*|\s+x\s+|,\s*" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ', '
        if ($arts) { return @($arts, $q.Groups['t'].Value.Trim()) }
    }
    $m = [regex]::Match($t, "^(?<a>.+?)\s+$Dash\s+(?<t>.+)$")
    if ($m.Success) { return @($m.Groups['a'].Value.Trim(), $m.Groups['t'].Value.Trim().Trim('"', '“', '”', '«', '»', ' ')) }
    $u = $uploader -replace '(?i)\s*-\s*topic$', '' -replace '(?i)vevo$', '' -replace '(?i)\s+(officiel|officielle|official|music|musique)$', ''
    if ($artist) { $u = $artist }
    return @($u.Trim(), $t)
}
function Get-SafeName([string]$n) {
    $n = $n -replace '[<>:"/\\|?*\x00-\x1f]', '' -replace '\s{2,}', ' '
    $n = $n.Trim().TrimEnd('.', ' ')
    if ($n.Length -gt 150) { $n = $n.Substring(0, 150).Trim() }
    return $n
}
# Valeur littérale pour --parse-metadata (« @@ valeur:@@ (?P<meta_x>.+) »)
function Get-MetaArg([string]$v, [string]$field) {
    $v = $v -replace '%', '%%' -replace ':', '\:'
    return ('@@ ' + $v + ':@@ (?P<meta_' + $field + '>.+)')
}

function Get-CodecName([string]$c) {
    if ($c -match 'opus') { return 'Opus' }
    if ($c -match 'mp4a|aac') { return 'AAC' }
    if ($c -match 'vorbis') { return 'Vorbis' }
    if ($c -match 'mp3') { return 'MP3' }
    return ''
}

function Start-Next {
    if ($script:proc) { return }
    if ((Get-SetupState) -ne 'pret') { return }
    $item = $null
    foreach ($q in $queue) { if ($q.status -eq 'attente') { $item = $q; break } }
    if (-not $item) { return }

    $script:logFile = Join-Path $Data ('job-' + $item.id + '.log')
    if ($item.dz -and -not $item.url) {
        # Titre Deezer : on cherche d'abord sur YouTube Music (versions album), puis sur YouTube
        $item.status = 'recherche'; $item.phase = 'resolve'
        $qs = "$($item.dz.artist) $($item.dz.title)"
        $a = @('--encoding', 'utf-8', '--flat-playlist', '--no-warnings', '--print', '[R]%(id)s|%(duration)s|%(artists.0,artist,channel,uploader)s|%(title)s')
        if ($item.resolveStep -eq 0) { $a += @('--playlist-end', '5', ('https://music.youtube.com/search?q=' + [uri]::EscapeDataString($qs) + '#songs')) }
        else { $a += ('ytsearch6:' + $qs) }
        if ($script:settings.cookies -eq 'firefox') { $a += @('--cookies-from-browser', 'firefox') }
        $argLine = ($a | ForEach-Object { Quote $_ }) -join ' '
        $script:proc = Start-Process -FilePath $YtDlp -ArgumentList $argLine -NoNewWindow -PassThru -RedirectStandardOutput $script:logFile -RedirectStandardError ($script:logFile + '.err')
        $null = $script:proc.Handle
        $script:current = $item
        return
    }
    $a = @('--encoding', 'utf-8', '--no-playlist', '-f', 'bestaudio/best')

    if (-not $item.analysed) {
        # Étape 1 : analyse de la piste audio source (sans téléchargement)
        $item.status = 'analyse'
        $item.phase = 'probe'
        $a += @('--simulate', '--print', '[A]%(abr)s|%(acodec)s|%(duration)s|%(artist)s|%(track)s|%(id)s|%(uploader)s|%(duration_string)s|%(thumbnail)s|%(title)s', '--print', '[C]%(chapters)j')
    } else {
        # Étape 2 : téléchargement et conversion
        $item.status = 'telechargement'
        $item.phase = 'download'
        $item.progress = 0
        $a += @(
            '--newline', '--progress', '--no-simulate', '--windows-filenames',
            '--retries', '5', '--fragment-retries', '5', '--force-overwrites',
            '--ffmpeg-location', $Bin,
            '-x', '--audio-format', 'mp3', '--audio-quality', ('{0}K' -f $item.quality),
            '--embed-thumbnail', '--embed-metadata', '--convert-thumbnails', 'jpg',
            '--progress-template', 'download:[P]%(progress.downloaded_bytes)s/%(progress.total_bytes,progress.total_bytes_estimate)s',
            '--print', 'before_dl:[I]%(id)s|%(uploader)s|%(duration_string)s|%(title)s',
            '--print', 'after_move:[F]%(filepath)s'
        )
        # Nom de fichier et tags propres + pochette carrée
        $outName = '%(title)s'
        $item.cleaned = [bool](($script:settings.clean -or $item.dz) -and $item.cleanTitle)
        if ($item.cleaned) {
            $a += @('--parse-metadata', (Get-MetaArg $item.cleanTitle 'title'))
            if ($item.dz -and $item.dz.album) { $a += @('--parse-metadata', (Get-MetaArg $item.dz.album 'album')) }
            $base = $item.cleanTitle
            if ($item.cleanArtist) {
                $a += @('--parse-metadata', (Get-MetaArg $item.cleanArtist 'artist'))
                $base = $item.cleanArtist + ' - ' + $item.cleanTitle
            }
            $safe = Get-SafeName $base
            if ($safe) { $outName = $safe -replace '%', '%%' }
            $a += @('--postprocessor-args', 'ThumbnailsConvertor:-qmin 1 -q:v 1 -vf crop="''if(gt(ih,iw),iw,ih)'':''if(gt(iw,ih),ih,iw)''"')
        }
        $a += @('-o', (Join-Path (Get-Out) ($outName + '.%(ext)s')))

        # Ne garder que la musique : passages non musicaux (SponsorBlock) + silences de début/fin
        $af = @()
        $item.trimmed = [bool]$script:settings.trim
        if ($item.trimmed) {
            $a += @('--sponsorblock-remove', 'music_offtopic')
            $sil = 'silenceremove=start_periods=1:start_threshold=-50dB:start_silence=0.3'
            # La coupe de fin passe par une inversion du son en mémoire : réservée aux titres de moins de 15 min
            if ($item.seconds -gt 0 -and $item.seconds -le 900) { $af += "$sil,areverse,$sil,areverse" } else { $af += $sil }
        }
        $item.normalized = [bool]$script:settings.normalize
        if ($item.normalized) { $af += 'loudnorm=I=-14:TP=-1.5:LRA=11' }
        if ($af.Count) { $a += @('--postprocessor-args', ('ExtractAudio:-af ' + ($af -join ',') + ' -ar 44100')) }
    }
    # En cas de blocage YouTube, chaque nouvelle tentative passe par d'autres clients
    $client = $Clients[[math]::Min($item.attempt, $Clients.Count - 1)]
    if ($client) { $a += @('--extractor-args', $client) }
    if ($script:settings.cookies -eq 'firefox') { $a += @('--cookies-from-browser', 'firefox') }
    $a += $item.url
    $argLine = ($a | ForEach-Object { Quote $_ }) -join ' '
    $script:proc = Start-Process -FilePath $YtDlp -ArgumentList $argLine -NoNewWindow -PassThru `
        -RedirectStandardOutput $script:logFile -RedirectStandardError ($script:logFile + '.err')
    $null = $script:proc.Handle   # nécessaire pour lire ExitCode ensuite
    $script:current = $item
}

function Remove-JobLogs {
    foreach ($f in @($script:logFile, ($script:logFile + '.err'))) {
        try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Update-Job {
    if (-not $script:proc) { Start-Next; return }
    $item = $script:current

    foreach ($l in (Read-Shared $script:logFile)) {
        if ($l.StartsWith('[A]')) {
            $p = $l.Substring(3) -split '\|', 10
            if ($p.Count -eq 10) {
                $item.srcAbrRaw = $p[0]; $item.srcCodecRaw = $p[1]
                $sec = 0.0
                if ([double]::TryParse($p[2], [Globalization.NumberStyles]::Float, $Inv, [ref]$sec)) { $item.seconds = [int]$sec }
                $item.rawArtist = $p[3]; $item.rawTrack = $p[4]
                $item.vid = $p[5]; $item.uploader = $p[6]; $item.duration = $p[7]; $item.title = $p[9]
                if ($p[8] -ne 'NA') { $item.thumb = $p[8] }
            }
        } elseif ($l.StartsWith('[C]')) {
            $item.chapters = ([regex]::Matches($l, '"start_time"')).Count
        } elseif ($l.StartsWith('[I]')) {
            $p = $l.Substring(3) -split '\|', 4
            if ($p.Count -eq 4 -and -not $item.title) { $item.vid = $p[0]; $item.uploader = $p[1]; $item.duration = $p[2]; $item.title = $p[3] }
        } elseif ($l.StartsWith('[P]')) {
            $n = $l.Substring(3) -split '/'
            $d = 0.0; $t = 0.0
            if ($n.Count -gt 1 -and
                [double]::TryParse($n[0], [Globalization.NumberStyles]::Float, $Inv, [ref]$d) -and
                [double]::TryParse($n[1], [Globalization.NumberStyles]::Float, $Inv, [ref]$t) -and $t -gt 0) {
                $item.progress = [math]::Min(100, [math]::Round($d * 100 / $t))
            }
        } elseif ($l.StartsWith('[F]')) {
            $item.file = $l.Substring(3).Trim()
        }
    }
    if ($item.status -eq 'telechargement' -and $item.progress -ge 100) { $item.status = 'conversion' }

    if (-not $script:proc.HasExited) { return }
    $code = $script:proc.ExitCode

    if ($item.phase -eq 'resolve') {
        if ($item.status -ne 'annule') {
            $m = Get-DeezerMatch $item.dz $script:logFile ($item.resolveStep -eq 0)
            if ($m -and $m.score -ge 55) {
                $item.url = "https://www.youtube.com/watch?v=$($m.id)"; $item.vid = $m.id; $item.match = $m.title; $item.status = 'attente'
            } elseif ($item.resolveStep -eq 0) {
                $item.resolveStep = 1; $item.status = 'attente'
            } else {
                $item.status = 'erreur'
                $item.error = 'Pas trouvé sur YouTube avec certitude : clique sur la loupe pour choisir toi-même la bonne version'
            }
        }
        Remove-JobLogs; $script:proc = $null; $script:current = $null
        Start-Next
        return
    }
    if ($item.phase -eq 'probe') {
        # Fin de l'analyse : on fixe le débit utile, puis on enchaîne sur le téléchargement.
        # Si l'analyse échoue, le téléchargement donnera l'erreur réelle (avec ses nouvelles tentatives).
        if ($item.status -ne 'annule') {
            $abr = 0.0
            if ([double]::TryParse([string]$item.srcAbrRaw, [Globalization.NumberStyles]::Float, $Inv, [ref]$abr) -and $abr -gt 0) {
                $item.srcAbr = [int][math]::Round($abr)
            }
            $item.srcCodec = Get-CodecName $item.srcCodecRaw
            if ($item.auto) { $item.quality = Get-Target $item.srcAbrRaw $item.srcCodecRaw }
            if ($item.dz) {
                # Titre venu de Deezer : nom, artiste et album exacts de Deezer
                $item.cleanArtist = $item.dz.artist; $item.cleanTitle = $item.dz.title
                $item.title = $item.dz.title; $item.uploader = $item.dz.artist
            } elseif ($script:settings.clean -and $item.title) {
                $cm = Get-CleanMeta $item.title $item.uploader $item.rawArtist $item.rawTrack
                $item.cleanArtist = $cm[0]; $item.cleanTitle = $cm[1]
                if ($item.cleanTitle) { $item.title = $item.cleanTitle; if ($item.cleanArtist) { $item.uploader = $item.cleanArtist } }
            }
            $item.analysed = $true
            $item.status = 'attente'
        }
    } elseif ($item.status -ne 'annule') {
        if ($code -eq 0 -and $item.file -and (Test-Path -LiteralPath $item.file)) {
            if ($item.dz -and $item.dz.cover) { Set-Mp3Cover $item.file $item.dz.cover }
            $fi = Get-Item -LiteralPath $item.file
            $h = [PSCustomObject]@{
                id = $item.id; vid = $item.vid; title = $item.title; uploader = $item.uploader
                duration = $item.duration; file = $fi.Name; path = $fi.FullName; size = $fi.Length; quality = $item.quality
                srcAbr = $item.srcAbr; srcCodec = $item.srcCodec; thumb = $item.thumb; normalized = $item.normalized; trimmed = $item.trimmed; cleaned = $item.cleaned
                chapters = $item.chapters; date = (Get-Date).ToString('dd/MM/yyyy HH:mm')
            }
            if ($item.dz) { $h | Add-Member -NotePropertyName dz -NotePropertyValue $item.dz.id -Force; if ($item.dz.cover) { $h.thumb = $item.dz.cover } }
            # Un même titre retéléchargé remplace l'ancienne entrée (même fichier)
            foreach ($old in @($history | Where-Object { (Get-HistPath $_) -eq $fi.FullName })) { $history.Remove($old) }
            [void]$history.Insert(0, $h)
            Save-History
            $queue.Remove($item)
        } else {
            $err = Read-Shared ($script:logFile + '.err') | Where-Object { $_ -match 'ERROR' } | Select-Object -Last 1
            if (-not $err) { $err = "Échec du téléchargement (code $code)" }
            $err = ($err -replace '^.*?ERROR:\s*', '' -replace '^\[[^\]]+\]\s*[\w-]+:\s*', '')
            $blocked = $err -match '403|Forbidden|Sign in|bot|PO Token|format is not available'
            if ($blocked -and $item.attempt -lt ($Clients.Count - 1)) {
                $item.attempt++
                $item.status = 'attente'   # relancée aussitôt avec d'autres clients
                $item.progress = 0
            } else {
                $item.status = 'erreur'
                $item.error = $err
                $item.blocked = $blocked
            }
        }
    }
    Remove-JobLogs
    $script:proc = $null
    $script:current = $null
    Start-Next
}

# =====================================================================
#  Recherche multi-sources (YouTube Music, YouTube, SoundCloud), lancées en parallèle
# =====================================================================
$script:search = @{ status = 'vide'; q = ''; count = 8; results = @(); sources = @{} }
$script:searchProcs = @{}
$script:searchRaw = @{}

function Stop-Searches {
    foreach ($pr in $script:searchProcs.Values) { if ($pr -and -not $pr.HasExited) { try { $pr.Kill() } catch {} } }
    $script:searchProcs = @{}
    $script:searchRaw = @{}
}

function Start-Search([string]$q, [int]$count = 8) {
    Stop-Searches
    $q = $q.Trim()
    if (-not $q) { $script:search = @{ status = 'vide'; q = ''; count = 8; results = @(); sources = @{} }; return }
    $script:search = @{ status = 'recherche'; q = $q; count = $count; results = @(); sources = @{} }
    if ((Get-SetupState) -eq 'installation' -or -not (Test-Path -LiteralPath $YtDlp)) { $script:search.status = 'erreur'; return }
    $tpl = '[S]%(id)s|%(duration_string)s|%(artists.0,artist,channel,uploader)s|%(webpage_url,url)s|%(thumbnails.-1.url,thumbnail)s|%(title)s'
    foreach ($src in $SourceNames.Keys) {
        if (@($script:settings.sources) -notcontains $src) { continue }
        $a = @('--encoding', 'utf-8', '--flat-playlist', '--no-warnings', '--print', $tpl)
        switch ($src) {
            'youtube'    { $a += ('ytsearch' + $count + ':' + $q) }
            'soundcloud' { $a += ('scsearch' + $count + ':' + $q) }
            'ytmusic'    { $a += @('--playlist-end', [string]$count, ('https://music.youtube.com/search?q=' + [uri]::EscapeDataString($q) + '#songs')) }
        }
        if ($script:settings.cookies -eq 'firefox' -and $src -ne 'soundcloud') { $a += @('--cookies-from-browser', 'firefox') }
        $script:search.sources[$src] = 'recherche'
        $script:searchProcs[$src] = Start-Proc $YtDlp $a (Join-Path $Data "recherche-$src.log")
    }
    if (-not $script:searchProcs.Count) { $script:search.status = 'aucun' }
}

# Clé de comparaison « artiste titre » pour repérer un même morceau sur deux sources
function Get-SongKey([string]$artist, [string]$title) {
    $cm = Get-CleanMeta $title $artist '' ''
    return (($cm[0] + ' ' + $cm[1]).ToLower() -replace '[^\p{L}\p{N}]', '')
}

function Merge-Search {
    $out = New-Object System.Collections.ArrayList
    $seenIds = @{}; $seenKeys = @{}
    foreach ($src in $SourceNames.Keys) {
        foreach ($r in @($script:searchRaw[$src])) {
            if (-not $r) { continue }
            $isYt = $src -ne 'soundcloud'
            # Un même morceau sur YouTube Music et YouTube est marqué « doublon » : masqué dans « Tout »
            # (version YouTube Music privilégiée), mais toujours visible dans l'onglet de sa source
            $dup = ($isYt -and $seenIds.ContainsKey($r.id)) -or ($src -eq 'youtube' -and $r.key -and $seenKeys.ContainsKey($r.key))
            if ($isYt) { $seenIds[$r.id] = $true }
            if ($src -eq 'ytmusic' -and $r.key) { $seenKeys[$r.key] = $true }
            $r | Add-Member -NotePropertyName dup -NotePropertyValue $dup -Force
            [void]$out.Add($r)
        }
    }
    $script:search.results = @($out)
}

function Update-Search {
    if (-not $script:searchProcs.Count) { return }
    $changed = $false
    foreach ($src in @($script:searchProcs.Keys)) {
        $pr = $script:searchProcs[$src]
        if (-not $pr.HasExited) { continue }
        $res = @()
        foreach ($l in (Read-Shared (Join-Path $Data "recherche-$src.log"))) {
            if (-not $l.StartsWith('[S]')) { continue }
            $p = $l.Substring(3) -split '\|', 6
            if ($p.Count -ne 6 -or $p[0] -eq 'NA' -or $p[5] -eq 'NA') { continue }
            $f = @($p | ForEach-Object { if ($_ -eq 'NA') { '' } else { $_ } })
            $url = $f[3]
            if ($src -ne 'soundcloud') {
                if ($f[0] -notmatch '^[\w-]{11}$') { continue }
                $url = 'https://www.youtube.com/watch?v=' + $f[0]
            } elseif ($url -notmatch '^https://soundcloud\.com/') { continue }
            $res += [PSCustomObject]@{
                src = $src; id = $f[0]; duration = $f[1]; channel = $f[2]; url = $url; thumb = $f[4]; title = $f[5]
                key = (Get-SongKey $f[2] $f[5])
            }
        }
        $script:searchRaw[$src] = $res
        $script:search.sources[$src] = $(if ($res.Count) { 'ok' } elseif ($pr.ExitCode -eq 0) { 'aucun' } else { 'erreur' })
        $script:searchProcs.Remove($src)
        $changed = $true
    }
    if (-not $changed) { return }
    Merge-Search   # les résultats s'affichent au fur et à mesure que chaque source répond
    if (-not $script:searchProcs.Count) {
        $st = @($script:search.sources.Values)
        $script:search.status = $(if (@($script:search.results | Where-Object { -not $_.dup }).Count) { 'ok' } elseif ($st -contains 'erreur' -and $st -notcontains 'aucun') { 'erreur' } else { 'aucun' })
    }
}

# =====================================================================
#  Séparation voix / instrumental (Demucs, module optionnel)
# =====================================================================
$script:sepJob = $null
$script:sepInstallError = ''
$sepQueue = New-Object System.Collections.ArrayList
$script:sepProc = $null
$script:sepCur = $null

function Start-SepInstall {
    $script:sepInstallError = ''
    $script:sepJob = Start-Job -ArgumentList $Bin, [bool]$script:gpuName, $TorchCuda -ScriptBlock {
        param($Bin, $gpu, $cudaIdx)
        $ErrorActionPreference = 'Continue'
        $env:TORCH_HOME = Join-Path $Bin 'modeles'
        $py = Join-Path $Bin 'python'
        $pyexe = Join-Path $py 'python.exe'
        $log = Join-Path $Bin 'data\separation-install.log'
        $stepFile = Join-Path $Bin 'data\separation-etape.txt'
        function Step($t) { Set-Content -LiteralPath $stepFile -Value $t -Encoding UTF8 }
        function Check($msg) {
            if ($LASTEXITCODE -ne 0) {
                # Remonte la dernière erreur de pip pour l'afficher dans l'application
                $last = Get-Content -LiteralPath $log -Tail 60 -ErrorAction SilentlyContinue |
                    Where-Object { $_ -match 'ERROR|Error:' } | Select-Object -Last 1
                if ($last) { $last = ' : ' + ($last -replace '^.*?(ERROR:?\s*)', '').Trim() }
                throw "$msg$last (détails : outils\data\separation-install.log)"
            }
        }

        if (-not (Test-Path -LiteralPath $pyexe)) {
            Step 'Téléchargement de Python…'
            $zip = Join-Path $Bin 'python.zip'
            & curl.exe -L --fail -s -o $zip 'https://www.python.org/ftp/python/3.12.10/python-3.12.10-embed-amd64.zip'
            Check 'Téléchargement de Python impossible'
            [void](New-Item -ItemType Directory -Path $py -Force)
            & tar.exe -xf $zip -C $py
            Check 'Extraction de Python impossible'
            Remove-Item -LiteralPath $zip -Force
            # Python « embarqué » : il faut activer site-packages pour pouvoir installer des modules
            $pth = Get-ChildItem -LiteralPath $py -Filter 'python*._pth' | Select-Object -First 1
            if ($pth) { (Get-Content -LiteralPath $pth.FullName) -replace '^#\s*import site', 'import site' | Set-Content -LiteralPath $pth.FullName -Encoding ASCII }
        }
        & $pyexe -m pip --version *> $null
        if ($LASTEXITCODE -ne 0) {
            Step 'Installation de pip…'
            $gp = Join-Path $py 'get-pip.py'
            & curl.exe -L --fail -s -o $gp 'https://bootstrap.pypa.io/get-pip.py'
            Check 'Téléchargement de pip impossible'
            & $pyexe $gp --no-warn-script-location *>> $log
            Check 'Installation de pip impossible'
        }
        # --only-binary : uniquement des paquets prêts à l'emploi (le Python embarqué ne sait pas compiler)
        $pipArgs = @('-m', 'pip', 'install', '--no-warn-script-location', '--disable-pip-version-check', '--only-binary=:all:')
        if ($gpu) {
            Step 'Installation de PyTorch pour carte NVIDIA (le plus long, environ 2,5 Go)…'
            & $pyexe @pipArgs torch==2.5.1 --index-url $cudaIdx *>> $log
            Check 'Installation de PyTorch impossible'
        } else {
            Step 'Installation de PyTorch (le plus long, environ 250 Mo)…'
            & $pyexe @pipArgs torch==2.5.1 *>> $log
            Check 'Installation de PyTorch impossible'
        }
        Step 'Installation de Demucs…'
        & $pyexe @pipArgs demucs==4.1.0 numpy *>> $log
        Check 'Installation de Demucs impossible'
        Step 'Téléchargement du modèle de séparation…'
        & $pyexe -c "from demucs.pretrained import get_model; get_model('htdemucs')" *>> $log
        Check 'Téléchargement du modèle impossible'
        if ($gpu) {
            $r = & $pyexe -c "import torch; print('OK|' + torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'NON')" 2>> $log
            if ("$r" -like 'OK|*') { Set-Content -LiteralPath (Join-Path $py 'gpu-ok.txt') -Value ("$r".Substring(3)) -Encoding UTF8 }
        }
        Set-Content -LiteralPath (Join-Path $py 'demucs-ok.txt') -Value 'ok'
    }
}

# Passage d'un module déjà installé (version processeur) à la version carte graphique NVIDIA
$script:gpuJob = $null
$script:gpuError = ''
function Start-GpuInstall {
    $script:gpuError = ''
    $script:gpuJob = Start-Job -ArgumentList $Bin, $TorchCuda -ScriptBlock {
        param($Bin, $cudaIdx)
        $ErrorActionPreference = 'Continue'
        $pyexe = Join-Path $Bin 'python\python.exe'
        $log = Join-Path $Bin 'data\gpu-install.log'
        & $pyexe -m pip install --no-warn-script-location --disable-pip-version-check --only-binary=:all: --force-reinstall --no-deps torch==2.5.1 --index-url $cudaIdx *> $log
        if ($LASTEXITCODE -ne 0) {
            $last = Get-Content -LiteralPath $log -Tail 40 -ErrorAction SilentlyContinue | Where-Object { $_ -match 'ERROR' } | Select-Object -Last 1
            throw ('Téléchargement de PyTorch pour NVIDIA impossible' + $(if ($last) { ' : ' + ($last -replace '^.*?ERROR:?\s*', '').Trim() } else { '' }))
        }
        & $pyexe -m pip install --no-warn-script-location --disable-pip-version-check --only-binary=:all: torch==2.5.1 --index-url $cudaIdx --extra-index-url https://pypi.org/simple *>> $log
        $r = & $pyexe -c "import torch; print('OK|' + torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'NON')" 2>> $log
        if ("$r" -notlike 'OK|*') { throw 'Ta carte NVIDIA n''est pas reconnue : mets à jour son pilote (GeForce Experience ou nvidia.com/drivers), redémarre le PC puis réessaie.' }
        Set-Content -LiteralPath (Join-Path $Bin 'python\gpu-ok.txt') -Value ("$r".Substring(3)) -Encoding UTF8
    }
}
function Get-GpuState {
    if ($script:gpuJob -and $script:gpuJob.State -eq 'Running') { return 'installation' }
    if (Test-Path -LiteralPath $GpuMarker) { return 'pret' }
    if ($script:gpuJob -and $script:gpuJob.State -eq 'Failed') {
        if (-not $script:gpuError) { try { $script:gpuError = $script:gpuJob.ChildJobs[0].JobStateInfo.Reason.Message } catch {}; if (-not $script:gpuError) { $script:gpuError = 'Installation interrompue.' } }
        return 'erreur'
    }
    if ($script:gpuName) { return 'dispo' }
    return 'aucune'
}
function Get-GpuName { if (Test-Path -LiteralPath $GpuMarker) { try { $n = (Get-Content -LiteralPath $GpuMarker -Raw -Encoding UTF8).Trim(); if ($n) { return $n } } catch {} }; return $script:gpuName }

function Get-SepState {
    $job = $script:sepJob
    if ($job -and $job.State -eq 'Running') { return 'installation' }
    if (Test-Path -LiteralPath $SepMarker) { return 'pret' }
    if ($job -and $job.State -eq 'Failed') {
        if (-not $script:sepInstallError) {
            try { $script:sepInstallError = $job.ChildJobs[0].JobStateInfo.Reason.Message } catch {}
            if (-not $script:sepInstallError) { $script:sepInstallError = 'Installation interrompue.' }
        }
        return 'erreur'
    }
    return 'absent'
}
function Get-SepStep { if (Test-Path -LiteralPath $SepStepFile) { try { return (Get-Content -LiteralPath $SepStepFile -Raw -Encoding UTF8).Trim() } catch {} }; return '' }
function Find-Sep($id) { foreach ($q in $sepQueue) { if ($q.id -eq $id) { return $q } }; return $null }

function Start-Proc([string]$exe, [string[]]$a, [string]$log) {
    $argLine = ($a | ForEach-Object { Quote $_ }) -join ' '
    $pr = Start-Process -FilePath $exe -ArgumentList $argLine -NoNewWindow -PassThru `
        -RedirectStandardOutput $log -RedirectStandardError ($log + '.err')
    $null = $pr.Handle
    return $pr
}

# Encode une piste séparée en MP3 en reprenant les tags et la pochette de l'original
function Start-StemEncode($it, [string]$wav, [string]$out, [string]$label) {
    $h = Find-Hist $it.id
    $a = @('-y', '-loglevel', 'error', '-i', $wav, '-i', (Get-HistPath $h), '-map', '0:a', '-map', '1:v?',
        '-c:a', 'libmp3lame', '-b:a', ('{0}k' -f [int]$h.quality), '-c:v', 'copy', '-map_metadata', '1', '-id3v2_version', '3',
        '-metadata', ('title=' + $h.title + ' (' + $label + ')'), $out)
    $script:sepProc = Start-Proc $Ffmpeg $a (Join-Path $it.tmp 'ffmpeg.log')
}

function Start-NextSep {
    if ($script:sepProc -or (Get-SepState) -ne 'pret' -or (Get-GpuState) -eq 'installation') { return }
    $it = $null
    foreach ($q in $sepQueue) { if ($q.status -eq 'attente') { $it = $q; break } }
    if (-not $it) { return }
    $h = Find-Hist $it.id
    if (-not $h -or -not (Test-Path -LiteralPath (Get-HistPath $h))) { $it.status = 'erreur'; $it.error = 'Fichier introuvable'; return }
    $it.tmp = Join-Path $Data ('sep-' + $it.id)
    if (Test-Path -LiteralPath $it.tmp) { Remove-Item -LiteralPath $it.tmp -Recurse -Force }
    [void](New-Item -ItemType Directory -Path $it.tmp)
    $it.status = 'separation'; $it.phase = 'demucs'; $it.progress = 0
    if (-not $it.started) { $it.started = Get-Date }
    $it.gpu = [bool]((Get-GpuState) -eq 'pret' -and -not $it.cpuOnly)
    $a = @('-m', 'demucs', '--two-stems', 'vocals', '-n', 'htdemucs', '-o', $it.tmp, '--filename', '{stem}.{ext}')
    # Carte graphique : ~10 à 20 fois plus rapide. Sinon, recouvrement réduit (≈ 15 % plus rapide, différence inaudible).
    if ($it.gpu) { $a += @('-d', 'cuda') } else { $a += @('-d', 'cpu', '--overlap', '0.1') }
    $a += (Get-HistPath $h)
    $script:sepProc = Start-Proc $PyExe $a (Join-Path $it.tmp 'demucs.log')
    $script:sepCur = $it
}

function Update-Sep {
    if (-not $script:sepProc) { Start-NextSep; return }
    $it = $script:sepCur
    if ($it.phase -eq 'demucs') {
        # Progression de Demucs (barre tqdm sur la sortie d'erreur : « 45%| »)
        $txt = (Read-Shared (Join-Path $it.tmp 'demucs.log.err')) -join "`n"
        $m = [regex]::Matches($txt, '(\d{1,3})%\|')
        if ($m.Count) { $it.progress = [int]$m[$m.Count - 1].Groups[1].Value }
    }
    if (-not $script:sepProc.HasExited) { return }
    $code = $script:sepProc.ExitCode
    $script:sepProc = $null
    if ($it.status -eq 'annule') { $script:sepCur = $null; Remove-Item -LiteralPath $it.tmp -Recurse -Force -ErrorAction SilentlyContinue; Start-NextSep; return }

    $h = Find-Hist $it.id
    $orig = Get-HistPath $h
    $base = Join-Path ([IO.Path]::GetDirectoryName($orig)) ([IO.Path]::GetFileNameWithoutExtension($orig))
    $voix = $base + ' (Voix).mp3'
    $instru = $base + ' (Instrumental).mp3'
    $wavDir = Join-Path $it.tmp 'htdemucs'

    $fail = $null
    if ($code -ne 0 -and $it.phase -eq 'demucs' -and $it.gpu) {
        # Problème sur la carte graphique (mémoire insuffisante, pilote…) : on refait ce titre sur le processeur
        $it.cpuOnly = $true; $it.status = 'attente'; $it.progress = 0
        Remove-Item -LiteralPath $it.tmp -Recurse -Force -ErrorAction SilentlyContinue
        $script:sepCur = $null; Start-NextSep; return
    }
    if ($code -ne 0) {
        $logName = if ($it.phase -eq 'demucs') { 'demucs.log.err' } else { 'ffmpeg.log.err' }
        $err = (Read-Shared (Join-Path $it.tmp $logName)) | Where-Object { $_ -match 'Error|error' } | Select-Object -Last 1
        $fail = if ($err) { $err.Trim() } else { "La séparation a échoué (code $code)" }
    } elseif ($it.phase -eq 'demucs') {
        if (-not (Test-Path -LiteralPath (Join-Path $wavDir 'vocals.wav'))) { $fail = 'Demucs n''a produit aucun fichier' }
        else { $it.status = 'encodage'; $it.phase = 'voix'; Start-StemEncode $it (Join-Path $wavDir 'vocals.wav') $voix 'Voix'; return }
    } elseif ($it.phase -eq 'voix') {
        $it.phase = 'instru'; Start-StemEncode $it (Join-Path $wavDir 'no_vocals.wav') $instru 'Instrumental'; return
    } else {
        $h | Add-Member -NotePropertyName voix -NotePropertyValue $voix -Force
        $h | Add-Member -NotePropertyName instru -NotePropertyValue $instru -Force
        Save-History
        $sepQueue.Remove($it)
        $secs = [int]((Get-Date) - $it.started).TotalSeconds
        $dur = $(if ($secs -ge 60) { '{0} min {1:00} s' -f [math]::Floor($secs / 60), ($secs % 60) } else { "$secs s" })
        Add-News ("« $($h.title) » séparé en $dur" + $(if ($it.gpu) { ' (carte graphique)' } elseif ($it.cpuOnly) { ' (processeur : la carte graphique a échoué sur ce titre)' } else { '' }))
    }
    if ($fail) { $it.status = 'erreur'; $it.error = $fail }
    Remove-Item -LiteralPath $it.tmp -Recurse -Force -ErrorAction SilentlyContinue
    $script:sepCur = $null
    Start-NextSep
}

# =====================================================================
#  Mises à jour de YT MP3 depuis GitHub
#  Un fichier récupéré par PowerShell n'a pas la marque « téléchargé d'Internet » : aucune alerte Windows.
# =====================================================================
$script:upd = @{ state = 'inconnu'; latest = ''; error = ''; notes = @() }   # inconnu | verif | ajour | dispo | erreur
$script:lastUpdCheck = [datetime]::MinValue
$script:updateWhenIdle = $false   # « installer à la fin des téléchargements »
$UpdateEvery = 1800               # vérification toutes les 30 min tant que l'application est ouverte
if ($env:YTMP3_UPDATE_EVERY_SEC) { $UpdateEvery = [int]$env:YTMP3_UPDATE_EVERY_SEC }
function Test-Busy { return [bool]($script:proc -or $script:sepProc -or $script:splitCur -or $script:expJob -or $script:mxRun -or $script:impJob -or @($queue | Where-Object { $_.status -eq 'attente' }).Count) }
$script:updJob = $null
$script:restartAfter = $false
$CanSelfUpdate = [bool]($Installed -and $SelfPath)

function ConvertTo-Ver([string]$v) {
    $p = @(($v.Trim() -split '\.') | Where-Object { $_ -match '^\d+$' })
    while ($p.Count -lt 3) { $p += '0' }
    return [version]($p[0..2] -join '.')
}
# Récupère un fichier du dépôt : texte (DownloadString) ou fichier (si $Dest). API d'abord, sinon raw.
function Get-RepoFile([string]$name, [string]$dest) {
    foreach ($src in @('api', 'raw')) {
        if ($src -eq 'api' -and -not $UpdateApi) { continue }
        try {
            $wc = New-WebClient
            $wc.Encoding = [Text.Encoding]::UTF8
            if ($src -eq 'api') { $wc.Headers['Accept'] = 'application/vnd.github.raw'; $u = "$UpdateApi/$($name)?ref=main" }
            else { $u = "$UpdateBase/$($name)?t=" + [DateTime]::UtcNow.Ticks }
            if ($dest) { $wc.DownloadFile($u, $dest); return $true }
            return $wc.DownloadString($u)
        } catch { if ($src -eq 'raw') { throw } }
    }
}

function New-WebClient {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
    $wc = New-Object Net.WebClient
    $wc.Headers['Cache-Control'] = 'no-cache'
    $wc.Headers['User-Agent'] = "YT-MP3/$AppVersion"
    return $wc
}

# $Manual : vérification demandée par l'utilisateur (affiche « Recherche… »). Les vérifications
# automatiques se font en silence et ne changent l'affichage que si une nouvelle version apparaît.
function Start-UpdateCheck([switch]$Manual) {
    if ($script:updJob -and $script:updJob.State -eq 'Running') { return }
    $script:lastUpdCheck = Get-Date
    if ($Manual -or $script:upd.state -eq 'inconnu') { $script:upd.state = 'verif'; $script:upd.error = '' }
    $script:updJob = Start-Job -ArgumentList $UpdateBase, $UpdateApi, $AppVersion -ScriptBlock {
        param($base, $api, $ver)
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
        function Get-Txt([string]$name) {
            foreach ($src in @('api', 'raw')) {
                if ($src -eq 'api' -and -not $api) { continue }
                try {
                    $wc = New-Object Net.WebClient
                    $wc.Encoding = [Text.Encoding]::UTF8
                    $wc.Headers['Cache-Control'] = 'no-cache'
                    $wc.Headers['User-Agent'] = "YT-MP3/$ver"
                    if ($src -eq 'api') { $wc.Headers['Accept'] = 'application/vnd.github.raw'; return $wc.DownloadString("$api/$($name)?ref=main") }
                    return $wc.DownloadString("$base/$($name)?t=" + [DateTime]::UtcNow.Ticks)
                } catch { if ($src -eq 'raw') { throw } }
            }
        }
        $v = (Get-Txt 'version.txt').Trim()
        $n = ''
        try { $n = Get-Txt 'notes.txt' } catch {}   # nouveautés : facultatif
        [PSCustomObject]@{ v = $v; notes = $n }
    }
}

function Update-UpdateCheck {
    $j = $script:updJob
    if (-not $j -or $j.State -eq 'Running') { return }
    try {
        $v = ''; $n = ''
        if ($j.State -eq 'Completed') {
            $r = @(Receive-Job $j -ErrorAction Stop) | Select-Object -Last 1
            if ($r) { $v = [string]$r.v; $n = [string]$r.notes }
        }
        if ($v -match '^\d+(\.\d+){0,3}$') {
            $script:upd.latest = $v
            $script:upd.error = ''
            $script:upd.state = $(if ((ConvertTo-Ver $v) -gt (ConvertTo-Ver $AppVersion)) { 'dispo' } else { 'ajour' })
            $script:upd.notes = @($n -split "`r?`n" | ForEach-Object { $_.Trim().TrimStart('-', '*', '•').Trim() } | Where-Object { $_ -and $_ -notmatch '^#' } | Select-Object -First 8)
        } elseif ($script:upd.state -ne 'dispo') {
            $script:upd.state = 'erreur'
            $script:upd.error = 'Impossible de joindre le site des mises à jour (connexion Internet ?)'
        }
    } catch {
        if ($script:upd.state -ne 'dispo') { $script:upd.state = 'erreur' }
        $script:upd.error = 'Impossible de joindre GitHub pour vérifier les mises à jour (connexion Internet ?). Réessaie plus tard.'
    }
    Remove-Job $j -Force -ErrorAction SilentlyContinue
    $script:updJob = $null
}

# Télécharge la nouvelle version, la contrôle, puis remplace l'ancienne. Renvoie un message d'erreur, ou '' si tout va bien.
function Invoke-SelfUpdate {
    if (-not $CanSelfUpdate) { return 'La mise à jour automatique fonctionne avec la version installée de YT MP3.' }
    if (Test-Busy) {
        return 'Attends la fin des téléchargements et séparations en cours, puis relance la mise à jour.'
    }
    $tmp = $SelfPath + '.new'
    try {
        [void](Get-RepoFile 'yt-mp3.ps1' $tmp)
        # Contrôles : c'est bien YT MP3, dans une version plus récente, et le script est valide
        $txt = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
        $m = [regex]::Match($txt, "(?m)^\`$AppVersion = '([0-9.]+)'")
        if (-not $m.Success) { throw 'Le fichier reçu n''est pas YT MP3.' }
        if ((ConvertTo-Ver $m.Groups[1].Value) -le (ConvertTo-Ver $AppVersion)) { throw 'Aucune version plus récente sur GitHub.' }
        $errs = $null
        [void][Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$errs)
        if ($errs -and $errs.Count) { throw 'le fichier reçu est incomplet ou abîmé, ta version actuelle est conservée. Réessaie dans quelques minutes.' }
        foreach ($f in @('app.ico', 'desinstaller.ps1')) {   # fichiers annexes : facultatifs
            try { [void](Get-RepoFile $f (Join-Path $Root "$f.new")); Move-Item -LiteralPath (Join-Path $Root "$f.new") -Destination (Join-Path $Root $f) -Force } catch {}
        }
        try { Start-Process -FilePath 'ie4uinit.exe' -ArgumentList '-show' -WindowStyle Hidden -ErrorAction Stop } catch {}   # nouvelle icône sur le raccourci du bureau
        Copy-Item -LiteralPath $SelfPath -Destination ($SelfPath + '.precedent') -Force
        Move-Item -LiteralPath $tmp -Destination $SelfPath -Force
        $newVer = $m.Groups[1].Value
        try { Set-Content -LiteralPath (Join-Path $Root 'installe.txt') -Value $newVer } catch {}
        try { Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\YTMP3' -Name DisplayVersion -Value $newVer -ErrorAction Stop } catch {}
        $script:restartAfter = $true
        return ''
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        $msg = $_.Exception.Message
        if ($_.Exception -is [Net.WebException] -or $msg -match 'DownloadFile|connexion|resolve|refused') { $msg = 'impossible de joindre GitHub (connexion Internet ?).' }
        return "Mise à jour impossible : $msg"
    }
}

# Retour à la version précédente : échange yt-mp3.ps1 et yt-mp3.ps1.precedent (on peut revenir à la plus récente ensuite)
$script:prevVer = @{ t = $null; v = '' }
function Get-PrevVersion {
    if (-not $CanSelfUpdate) { return '' }
    $f = $SelfPath + '.precedent'
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    $t = (Get-Item -LiteralPath $f).LastWriteTimeUtc
    if ($script:prevVer.t -ne $t) {
        $v = ''
        try { $m = [regex]::Match([IO.File]::ReadAllText($f, [Text.Encoding]::UTF8), "(?m)^\`$AppVersion = '([0-9.]+)'"); if ($m.Success) { $v = $m.Groups[1].Value } } catch {}
        $script:prevVer = @{ t = $t; v = $v }
    }
    if ($script:prevVer.v -eq $AppVersion) { return '' }
    return $script:prevVer.v
}
function Invoke-Rollback {
    $pv = Get-PrevVersion
    if (-not $pv) { return 'Aucune version précédente n''est disponible.' }
    if (Test-Busy) { return 'Attends la fin des téléchargements et séparations en cours, puis réessaie.' }
    $prev = $SelfPath + '.precedent'; $swap = $SelfPath + '.echange'
    try {
        $errs = $null
        [void][Management.Automation.Language.Parser]::ParseFile($prev, [ref]$null, [ref]$errs)
        if ($errs -and $errs.Count) { throw 'la copie de la version précédente est abîmée.' }
        Copy-Item -LiteralPath $SelfPath -Destination $swap -Force
        Copy-Item -LiteralPath $prev -Destination $SelfPath -Force
        Move-Item -LiteralPath $swap -Destination $prev -Force
        try { Set-Content -LiteralPath (Join-Path $Root 'installe.txt') -Value $pv } catch {}
        try { Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\YTMP3' -Name DisplayVersion -Value $pv -ErrorAction Stop } catch {}
        Write-Log "Retour à la version précédente : v$AppVersion → v$pv"
        $script:restartAfter = $true
        return ''
    } catch {
        Remove-Item -LiteralPath $swap -Force -ErrorAction SilentlyContinue
        return "Retour impossible : $($_.Exception.Message)"
    }
}

# =====================================================================
#  Télécommande sur téléphone : petit serveur sur le Wi-Fi de la maison (protégé par une clé secrète)
# =====================================================================
$script:remL = $null; $script:remPort = 0; $script:remError = ''
$script:remStatus = '{}'; $script:remLib = '[]'
$script:remQ = New-Object System.Collections.ArrayList
$script:remPhone = [datetime]::MinValue
function Get-LanIps {
    $ips = @()
    try {
        foreach ($ni in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up' -or $ni.NetworkInterfaceType -eq 'Loopback') { continue }
            $pr = $ni.GetIPProperties()
            $gw = @($pr.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -ne '0.0.0.0' }).Count
            foreach ($u in $pr.UnicastAddresses) {
                if ($u.Address.AddressFamily -ne 'InterNetwork') { continue }
                $a = $u.Address.ToString(); if ($a.StartsWith('127.') -or $a.StartsWith('169.254.')) { continue }
                $ips += [PSCustomObject]@{ ip = $a; gw = $gw; prio = $(if ($a -like '192.168.*') { 0 } elseif ($a -like '10.*') { 1 } else { 2 }) }
            }
        }
    } catch {}
    return @($ips | Sort-Object @{ e = { -$_.gw } }, prio | ForEach-Object { $_.ip } | Select-Object -Unique)
}
function Start-Remote {
    if ($script:remL) { return }
    if ($script:settings.remoteKey -notmatch '^[A-Za-z0-9]{8,32}$') {
        $chars = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'.ToCharArray()
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $b = New-Object byte[] 12; $rng.GetBytes($b)
        $script:settings.remoteKey = -join ($b | ForEach-Object { $chars[$_ % $chars.Length] }); Save-Settings
    }
    $script:remError = ''
    foreach ($p in 8790..8799) {
        try { $l = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Any, $p); $l.Start(); $script:remL = $l; $script:remPort = $p; break } catch {}
    }
    if (-not $script:remL) { $script:remError = 'Aucun port libre pour la télécommande (8790 à 8799)'; Write-Log $script:remError }
    else { Write-Log "Télécommande active sur le port $script:remPort"; Start-FwCheck }
}
# Pare-feu Windows : sans règle, un réseau Wi-Fi classé « Public » (ou un « Annuler » sur la question de Windows)
# bloque le téléphone sans aucun message : la page reste blanche puis « le serveur ne répondait plus »
$script:fw = @{ st = ''; prof = ''; blk = 0; job = $null; t = [datetime]::MinValue; err = '' }
$FwRule = 'YT MP3 (télécommande)'
function Start-FwCheck([int]$wait = 0) {
    if ($env:YTMP3_FWTEST) { $script:fw.st = $env:YTMP3_FWTEST; $script:fw.prof = 'Public'; $script:fw.t = Get-Date; return }
    if (-not (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue)) { $script:fw.st = 'na'; return }
    if ($script:fw.job) { try { Remove-Job $script:fw.job -Force -ErrorAction SilentlyContinue } catch {} }
    $script:fw.st = 'verif'; $script:fw.t = Get-Date
    $exe = (Get-Process -Id $PID).Path
    $script:fw.job = Start-Job -ArgumentList $FwRule, $exe, $wait -ScriptBlock {
        param($name, $exe, $wait)
        $end = (Get-Date).AddSeconds($wait)
        do {
            $ok = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Action -eq 'Allow' }).Count -gt 0
            $blk = @(Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue | Where-Object { $_.Program -and [Environment]::ExpandEnvironmentVariables($_.Program) -ieq $exe } | Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' }).Count
            if (($ok -and -not $blk) -or (Get-Date) -ge $end) { break }
            Start-Sleep -Seconds 2
        } while ($true)
        $prof = (@(Get-NetConnectionProfile -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.NetworkCategory }) | Select-Object -Unique) -join ', '
        @{ ok = $ok; blk = $blk; prof = $prof }
    }
}
function Update-FwCheck {
    $j = $script:fw.job
    if (-not $j -or $j.State -eq 'Running' -or $j.State -eq 'NotStarted') { return }
    try { $r = @(Receive-Job $j -ErrorAction SilentlyContinue | Where-Object { $_ -is [hashtable] }) | Select-Object -Last 1 } catch { $r = $null }
    try { Remove-Job $j -Force -ErrorAction SilentlyContinue } catch {}
    $script:fw.job = $null; $script:fw.t = Get-Date
    if ($r) { $script:fw.st = $(if ($r.ok -and -not $r.blk) { 'ok' } else { 'bloque' }); $script:fw.prof = [string]$r.prof; $script:fw.blk = [int]$r.blk }
    else { $script:fw.st = 'na' }
}
function Open-Firewall {
    if ($env:YTMP3_FWTEST) { $script:fw.st = 'ok'; return '' }
    if (-not (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue)) { return 'Pare-feu Windows introuvable sur ce PC' }
    $exe = (Get-Process -Id $PID).Path
    $n = $FwRule.Replace("'", "''"); $e = $exe.Replace("'", "''")
    # Règle limitée aux ports de la télécommande et aux appareils du réseau local (la box, le Wi-Fi de la maison)
    $cmd = @"
`$n = '$n'; `$exe = '$e'
Get-NetFirewallRule -DisplayName `$n -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName `$n -Description 'Télécommande YT MP3 : le téléphone du même Wi-Fi peut joindre ce PC (ports 8790 à 8799, réseau local seulement)' -Direction Inbound -Protocol TCP -LocalPort 8790-8799 -RemoteAddress LocalSubnet -Action Allow -Profile Any | Out-Null
Get-NetFirewallApplicationFilter | Where-Object { `$_.Program -and [Environment]::ExpandEnvironmentVariables(`$_.Program) -ieq `$exe } | Get-NetFirewallRule | Where-Object { `$_.Direction -eq 'Inbound' -and `$_.Action -eq 'Block' } | Remove-NetFirewallRule
"@
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    try { Start-Process -FilePath $exe -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $b64 -ErrorAction Stop | Out-Null }
    catch { Write-LogOnce 'fwopen' $_; return 'Autorisation refusée : clique de nouveau et réponds « Oui » à la question de Windows' }
    Write-Log 'Pare-feu : règle de la télécommande demandée'
    Start-FwCheck 40
    return ''
}
function Stop-Remote { if ($script:remL) { try { $script:remL.Stop() } catch {}; $script:remL = $null; $script:remPort = 0 } }
function Get-RemoteInfo {
    $ips = @(Get-LanIps)
    $urls = @($ips | ForEach-Object { "http://$($_):$($script:remPort)/tel?k=$($script:settings.remoteKey)" })
    Update-FwCheck
    return @{ on = [bool]$script:remL; urls = $urls; error = $script:remError; phone = [bool](((Get-Date) - $script:remPhone).TotalSeconds -lt 5); seen = ($script:remPhone -ne [datetime]::MinValue)
        fw = @{ st = $script:fw.st; prof = $script:fw.prof; blk = $script:fw.blk } }
}
function Send-Raw($ctx, [string]$json) { Send $ctx 200 $json 'application/json; charset=utf-8' }
function Invoke-Remote($ctx) {
    $k = ''; $m = [regex]::Match([string]$ctx.Query, '(?:^|&)k=([A-Za-z0-9]+)'); if ($m.Success) { $k = $m.Groups[1].Value }
    $good = $k -and $k -ceq $script:settings.remoteKey
    $path = $ctx.Path
    if ($ctx.Method -eq 'GET' -and $IconPng.ContainsKey($path)) { Send-Bytes $ctx $IconPng[$path] 'image/png'; return }
    if ($ctx.Method -eq 'GET' -and ($path -eq '/tel' -or $path -eq '/')) {
        if ($good) { Send $ctx 200 $TelHtml 'text/html; charset=utf-8' }
        else { Send $ctx 403 '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><body style="font:16px system-ui;background:#0b0c10;color:#eee;padding:30px">Lien de télécommande invalide ou périmé : rescanne le QR code affiché dans YT MP3 (onglet Mix, bouton Téléphone).</body>' 'text/html; charset=utf-8' }
        return
    }
    if (-not $good) { Send $ctx 403 '{"error":"cle"}' 'application/json'; return }
    $script:remPhone = Get-Date
    switch ($path) {
        '/tel/api/state' { Send-Raw $ctx $script:remStatus; return }
        '/tel/api/lib' { Send-Raw $ctx $script:remLib; return }
        '/tel/api/cmd' {
            $raw = [string]$ctx.Body
            if ($raw.Trim().StartsWith('{') -and $raw.Length -lt 2000) { if ($script:remQ.Count -gt 60) { $script:remQ.RemoveAt(0) }; [void]$script:remQ.Add($raw.Trim()) }
            Send-Raw $ctx '{"ok":true}'; return
        }
    }
    Send $ctx 404 '{}' 'application/json'
}

$script:pick = @{ status = 'vide'; n = 0; kind = ''; dir = '' }
$script:pickProc = $null
function Start-Pick([string]$kind, [string]$desc, [string]$start) {
    if ($script:pickProc -and -not $script:pickProc.HasExited) { try { $script:pickProc.Kill() } catch {} }
    $out = Join-Path $Data 'choix-dossier.txt'
    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    $q = { param($t) "'" + ([string]$t -replace "'", "''") + "'" }
    $ps = "Add-Type -AssemblyName System.Windows.Forms`n" +
        "`$f = New-Object System.Windows.Forms.Form; `$f.TopMost = `$true; `$f.ShowInTaskbar = `$false; `$f.Opacity = 0; `$f.StartPosition = 'CenterScreen'; `$f.Show(); `$f.Activate()`n" +
        $(if ($kind -eq 'pack') {
            "`$d = New-Object System.Windows.Forms.OpenFileDialog; `$d.Title = $(& $q $desc); `$d.Filter = 'Pack de sons (*.zip) ou son|*.zip;*.wav;*.mp3;*.ogg;*.flac;*.m4a|Tous les fichiers|*.*'; `$d.Multiselect = `$true; `$d.InitialDirectory = [Environment]::GetFolderPath('UserProfile') + '\Downloads'`n" +
            "`$r = ''; if (`$d.ShowDialog(`$f) -eq [System.Windows.Forms.DialogResult]::OK) { `$r = (`$d.FileNames -join '|') }`n"
        } else {
            "`$d = New-Object System.Windows.Forms.FolderBrowserDialog; `$d.Description = $(& $q $desc); `$d.ShowNewFolderButton = `$true`n" +
            $(if ($start) { "`$d.SelectedPath = $(& $q $start)`n" } else { '' }) +
            "`$r = ''; if (`$d.ShowDialog(`$f) -eq [System.Windows.Forms.DialogResult]::OK) { `$r = `$d.SelectedPath }`n"
        }) +
        "[IO.File]::WriteAllText($(& $q $out), 'ok|' + `$r, (New-Object Text.UTF8Encoding `$false))"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ps))
    $script:pick = @{ status = 'ouvert'; n = [int]$script:pick.n + 1; kind = $kind; dir = '' }
    try {
        $exe = (Get-Process -Id $PID).Path
        $script:pickProc = Start-Process -FilePath $exe -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $enc" -PassThru -ErrorAction Stop
        $null = $script:pickProc.Handle
    } catch { $script:pick.status = 'fini'; $script:pickProc = $null; Write-Log ('Choix de dossier impossible : ' + $_.Exception.Message) }
}
function Update-Pick {
    $pp = $script:pickProc; if (-not $pp -or -not $pp.HasExited) { return }
    $script:pickProc = $null
    $out = Join-Path $Data 'choix-dossier.txt'
    $dir = ''
    try { $t = [IO.File]::ReadAllText($out); if ($t.StartsWith('ok|')) { $dir = $t.Substring(3).Trim() } } catch {}
    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    if ($dir -and $script:pick.kind -eq 'out') { $script:settings.outDir = $dir; Save-Settings }
    $script:pick.dir = $dir; $script:pick.status = 'fini'
}

# Ouvre l'explorateur Windows AU PREMIER PLAN. Lancé depuis le moteur (en arrière-plan), Windows le laisse
# normalement derrière la fenêtre YT MP3 : un petit processus l'ouvre, retrouve sa fenêtre et la passe devant.
function Open-Explorer([string]$dir, [string]$select) {
    if ($select) { $dir = [IO.Path]::GetDirectoryName($select) }
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return }
    $q = { param($t) "'" + ([string]$t -replace "'", "''") + "'" }
    $ps = @'
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class YtFront {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr p);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool f);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int cx, int cy, uint f);
    public static void Front(IntPtr h) {
        if (IsIconic(h)) ShowWindow(h, 9);
        uint fg = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero), me = GetCurrentThreadId();
        bool at = fg != me && AttachThreadInput(me, fg, true);
        SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 3); SetWindowPos(h, new IntPtr(-2), 0, 0, 0, 0, 3);
        BringWindowToTop(h); SetForegroundWindow(h);
        if (at) AttachThreadInput(me, fg, false);
    }
}
"@
$sh = New-Object -ComObject Shell.Application
$before = @($sh.Windows() | ForEach-Object { try { [long]$_.HWND } catch { 0 } })
if ($sel) { Start-Process explorer.exe -ArgumentList ('/select,"' + $sel + '"') } else { Start-Process explorer.exe -ArgumentList ('"' + $dir + '"') }
for ($i = 0; $i -lt 50; $i++) {
    Start-Sleep -Milliseconds 120
    foreach ($w in @($sh.Windows())) {
        $p = ''; try { $p = [string]$w.Document.Folder.Self.Path } catch {}
        if ($p -and $p.TrimEnd('\') -ieq $dir.TrimEnd('\')) {
            $h = [long]$w.HWND
            if ($before -notcontains $h -or $i -gt 12) { [YtFront]::Front([IntPtr]$h); exit }   # nouvelle fenêtre (ou celle déjà ouverte sur ce dossier)
        }
    }
}
'@
    $ps = '$dir = ' + (& $q $dir) + "`n" + '$sel = ' + (& $q $select) + "`n" + $ps
    try {
        $exe = (Get-Process -Id $PID).Path
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ps))
        Start-Process -FilePath $exe -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $enc" -WindowStyle Hidden -ErrorAction Stop | Out-Null
    } catch {
        # Secours : ouverture simple (éventuellement derrière)
        try { if ($select) { Start-Process explorer.exe -ArgumentList ('/select,"' + $select + '"') } else { Start-Process explorer.exe -ArgumentList ('"' + $dir + '"') } }
        catch { Write-LogOnce 'ouverture de l''explorateur' $_ }
    }
}

function Restart-Self {
    $exe = (Get-Process -Id $PID).Path
    $a = "-NoProfile -ExecutionPolicy Bypass -File `"$SelfPath`" silencieux"
    try { Start-Process -FilePath $exe -ArgumentList ("-WindowStyle Hidden " + $a) -WindowStyle Hidden -ErrorAction Stop }
    catch { Start-Process -FilePath $exe -ArgumentList $a }
}

# =====================================================================
#  Enregistrement d'un mix (onglet Mix) : WebM/Opus reçu de la fenêtre -> MP3 dans la bibliothèque
# =====================================================================
$recQueue = New-Object System.Collections.ArrayList

function Save-Recording($ctx) {
    if ($ctx.Length -lt 1000) { return 'Enregistrement vide' }
    $id = [guid]::NewGuid().ToString('N').Substring(0, 10)
    $now = Get-Date
    $title = 'Mix du ' + $now.ToString('dd/MM/yyyy') + ' à ' + $now.ToString('HH\hmm')
    $src = Join-Path $Data "rec-$id.webm"
    $fs = [IO.File]::Create($src)
    try { $fs.Write($ctx.Bytes, 0, [int]$ctx.Length) } finally { $fs.Close() }
    $name = Get-SafeName ('Mix ' + $now.ToString('yyyy-MM-dd HH\hmm'))
    $out = Join-Path (Get-Out) ($name + '.mp3')
    $k = 2; while (Test-Path -LiteralPath $out) { $out = Join-Path (Get-Out) ("$name ($k).mp3"); $k++ }
    $a = @('-y', '-loglevel', 'error', '-i', $src, '-vn', '-c:a', 'libmp3lame', '-b:a', '256k',
        '-metadata', "title=$title", '-metadata', 'artist=Mix YT MP3', '-id3v2_version', '3', $out)
    $pr = Start-Proc $Ffmpeg $a (Join-Path $Data "rec-$id.log")
    [void]$recQueue.Add([PSCustomObject]@{ id = $id; proc = $pr; src = $src; out = $out; title = $title })
    return ''
}

function Update-Recordings {
    foreach ($r in @($recQueue)) {
        if (-not $r.proc.HasExited) { continue }
        if ($r.proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $r.out)) {
            $fi = Get-Item -LiteralPath $r.out
            $dur = ''
            try {
                $probe = Join-Path $Bin 'ffprobe.exe'
                if (Test-Path -LiteralPath $probe) {
                    $sec = [double]::Parse((& $probe -v error -show_entries format=duration -of csv=p=0 $r.out | Select-Object -First 1), $Inv)
                    $dur = '{0}:{1:00}' -f [math]::Floor($sec / 60), [math]::Floor($sec % 60)
                    if ($sec -ge 3600) { $dur = '{0}:{1:00}:{2:00}' -f [math]::Floor($sec / 3600), [math]::Floor(($sec % 3600) / 60), [math]::Floor($sec % 60) }
                }
            } catch {}
            [void]$history.Insert(0, [PSCustomObject]@{
                id = $r.id; vid = ''; title = $r.title; uploader = 'Mix YT MP3'; duration = $dur; file = $fi.Name; path = $fi.FullName
                size = $fi.Length; quality = 256; srcAbr = 0; srcCodec = ''; thumb = ''; normalized = $false; trimmed = $false; cleaned = $false
                date = (Get-Date).ToString('dd/MM/yyyy HH:mm')
            })
            Save-History
        }
        foreach ($f in @($r.src, (Join-Path $Data "rec-$($r.id).log"), (Join-Path $Data "rec-$($r.id).log.err"))) {
            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
        }
        $recQueue.Remove($r)
    }
}

# =====================================================================
#  Playlists YouTube : lecture d'une playlist, téléchargement complet, suivi des nouveaux titres
# =====================================================================
$FollowFile = Join-Path $Data 'playlists.json'
$script:follows = New-Object System.Collections.ArrayList
if (Test-Path -LiteralPath $FollowFile) {
    try { foreach ($f in @(Get-Content -LiteralPath $FollowFile -Raw -Encoding UTF8 | ConvertFrom-Json)) { if ($f) { [void]$script:follows.Add($f) } } } catch {}
}
function Save-Follows { ConvertTo-Json -InputObject @($script:follows) -Depth 6 | Set-Content -LiteralPath $FollowFile -Encoding UTF8 }
$script:pl = @{ status = 'vide' }
$script:plProc = $null
$script:news = New-Object System.Collections.ArrayList   # messages à afficher dans la fenêtre
$script:newsN = 0
# =====================================================================
#  Bibliothèque : les morceaux posés à la main dans le dossier MP3 apparaissent aussi
# =====================================================================
$LibExt = @('.mp3', '.m4a', '.aac', '.wav', '.flac', '.ogg', '.opus')
$script:lib = @{ job = $null; last = [datetime]::MinValue; want = $true; root = '' }
function Get-LibCandidates {
    $root = Get-Out
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $skipDirs = @((Get-UserSoundsDir), $Data)
    foreach ($h in $history) {
        foreach ($x in @((Get-HistPath $h), $h.voix, $h.instru)) { if ($x) { [void]$known.Add([string]$x) } }
        if ($h.splitDir) { $skipDirs += [string]$h.splitDir }
    }
    $limit = (Get-Date).AddSeconds(-20)   # fichier en cours d'écriture (téléchargement, mixtape…) : on attend qu'il soit fini
    $new = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue)) {
        if ($LibExt -notcontains $f.Extension.ToLower()) { continue }
        if ($known.Contains($f.FullName) -or $f.LastWriteTime -gt $limit) { continue }
        if ($f.Name -match ' \((Voix|Instrumental)\)\.mp3$' -or $f.Name.StartsWith('.')) { continue }
        $skip = $false; foreach ($d in $skipDirs) { if ($d -and $f.FullName.StartsWith($d.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $skip = $true; break } }
        if ($skip) { continue }
        [void]$new.Add($f.FullName)
        if ($new.Count -ge 400) { break }
    }
    return @($new)
}
function Start-LibScan {
    $script:lib.want = $false; $script:lib.last = Get-Date
    # Morceaux importés dont le fichier a été supprimé ou déplacé : retirés de la bibliothèque
    $gone = @($history | Where-Object { $_.local -and -not (Test-Path -LiteralPath (Get-HistPath $_)) })
    if ($gone.Count) { foreach ($g in $gone) { $history.Remove($g) }; Save-History }
    $paths = Get-LibCandidates
    if (-not $paths.Count) { return }
    $script:lib.job = Start-ProbeJob $paths 'scan'
}
# Lit titre, artiste, durée, débit et pochette d'une liste de fichiers (en tâche de fond)
function Start-ProbeJob($paths, [string]$tag) {
    $covers = Join-Path $Data 'pochettes'
    return Start-Job -ArgumentList $Ffmpeg, (Join-Path $Bin 'ffprobe.exe'), (@($paths) -join '|'), $covers, (Join-Path $Data "$tag.json") -ScriptBlock {
        param($ffmpeg, $ffprobe, $joined, $covers, $tmp)
        if (-not (Test-Path -LiteralPath $ffprobe)) { $ffprobe = 'ffprobe' }
        [void](New-Item -ItemType Directory -Path $covers -Force)
        foreach ($p in ($joined -split '\|')) {
            $r = @{ path = $p; title = ''; artist = ''; album = ''; secs = 0; kbps = 0; cover = '' }
            try {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                & $ffprobe -v error -show_entries 'format=duration,bit_rate:format_tags=title,artist,album:stream=codec_type,bit_rate:stream_disposition=attached_pic' -of json -o $tmp -i $p 2>$null
                $j = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8) | ConvertFrom-Json
                $t = $j.format.tags
                if ($t) { foreach ($n in $t.PSObject.Properties) { switch ($n.Name.ToLower()) { 'title' { $r.title = [string]$n.Value } 'artist' { $r.artist = [string]$n.Value } 'album' { $r.album = [string]$n.Value } } } }
                $r.secs = [int][math]::Round([double]::Parse([string]$j.format.duration, [Globalization.CultureInfo]::InvariantCulture))
                $au = @($j.streams | Where-Object { $_.codec_type -eq 'audio' -and $_.bit_rate })[0]   # débit de l'audio seul (sans la pochette)
                $br = $(if ($au) { $au.bit_rate } else { $j.format.bit_rate })
                if ($br) { $r.kbps = [int][math]::Round([double]$br / 1000) }
                if (@($j.streams | Where-Object { $_.codec_type -eq 'video' -and $_.disposition.attached_pic -eq 1 }).Count) {
                    $id = [guid]::NewGuid().ToString('N').Substring(0, 12); $jpg = Join-Path $covers "$id.jpg"
                    & $ffmpeg -nostdin -v error -y -i $p -an -frames:v 1 -vf 'scale=320:-2' $jpg 2>$null
                    if (Test-Path -LiteralPath $jpg) { $r.cover = "$id.jpg" }
                }
            } catch {}
            $r
        }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}
# « 01 - IGottaFeeling » → « IGottaFeeling » ; « Artiste - Titre » → artiste + titre
function Get-NameFromFile([string]$path) {
    $n = [IO.Path]::GetFileNameWithoutExtension($path) -replace '_', ' '
    $n = ($n -replace '^\s*\d{1,3}\s*[-.)–]\s*', '').Trim()
    if ($n -match '^(.+?)\s+[-–]\s+(.+)$') { return @{ artist = $Matches[1].Trim(); title = $Matches[2].Trim() } }
    return @{ artist = ''; title = $n }
}
function Update-LibScan {
    $j = $script:lib.job
    if ($j) {
        if ($j.State -eq 'Running' -or $j.State -eq 'NotStarted') { return }
        $res = @(Receive-Job $j -ErrorAction SilentlyContinue | Where-Object { $_ -is [hashtable] })
        Remove-Job $j -Force -ErrorAction SilentlyContinue; $script:lib.job = $null
        $n = Add-LibEntries $res
        if ($n) {
            Add-News ("$n morceau" + $(if ($n -gt 1) { 'x' } else { '' }) + ' trouvé' + $(if ($n -gt 1) { 's' } else { '' }) + ' dans ton dossier MP3 et ajouté' + $(if ($n -gt 1) { 's' } else { '' }) + ' à la bibliothèque')
            Write-Log "Bibliothèque : $n fichier(s) du dossier MP3 ajouté(s)"
        }
        return
    }
    if ($script:current) { return }   # téléchargement en cours : on scanne après
    $root = Get-Out
    if ($script:lib.root -ne $root) { $script:lib.root = $root; $script:lib.want = $true }   # dossier MP3 changé dans les paramètres
    if ($script:lib.want -or ((Get-Date) - $script:lib.last).TotalSeconds -ge 90) { Start-LibScan }
}
# Tri « naturel » comme l'explorateur Windows : 9 avant 10
function Get-NaturalKey([string]$t) { return [regex]::Replace($t.ToLower(), '\d+', { param($m) $m.Value.PadLeft(10, '0') }) }
function Add-LibEntries($res) {
        $known = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($h in $history) { [void]$known.Add((Get-HistPath $h)) }
        $n = 0
        # Les nouveaux morceaux arrivent en haut de la bibliothèque, dans l'ordre des fichiers (01, 02, 03…)
        $res = @($res | Where-Object { $_.path } | Sort-Object { Get-NaturalKey $_.path })
        foreach ($r in $res) {
            if (-not $r.path -or $known.Contains($r.path) -or -not (Test-Path -LiteralPath $r.path)) { continue }
            $fi = Get-Item -LiteralPath $r.path; $fn = Get-NameFromFile $r.path
            $title = $(if ($r.title) { $r.title } else { $fn.title }); $artist = $(if ($r.artist) { $r.artist } else { $fn.artist })
            $sec = [int]$r.secs
            $h = [PSCustomObject]@{
                id = [guid]::NewGuid().ToString('N').Substring(0, 10); vid = ''; title = $title; uploader = $artist
                duration = $(if ($sec) { '{0}:{1:00}' -f [math]::Floor($sec / 60), ($sec % 60) } else { '' })
                file = $fi.Name; path = $fi.FullName; size = $fi.Length; quality = [int]$r.kbps
                srcAbr = 0; srcCodec = ''; thumb = $(if ($r.cover) { "/pochette/$($r.cover)" } else { '' }); normalized = $false; trimmed = $false; cleaned = $false
                chapters = $null; date = $fi.LastWriteTime.ToString('dd/MM/yyyy HH:mm'); local = $true
            }
            [void]$history.Insert($n, $h); [void]$known.Add($fi.FullName); $n++
        }
        if ($n) { Save-History }
        return $n
}

# Auto-DJ sur un dossier choisi (n'importe où sur le PC) : ses morceaux rejoignent la bibliothèque et forment la liste de soirée
$script:fimp = @{ status = 'vide'; n = 0; dir = ''; name = ''; total = 0; ids = @(); job = $null; paths = @() }
function Start-FolderImport([string]$dir) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return 'Dossier introuvable' }
    if ($script:fimp.job) { return 'Un dossier est déjà en cours de lecture' }
    $files = @(Get-ChildItem -LiteralPath $dir -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $LibExt -contains $_.Extension.ToLower() -and $_.Name -notmatch ' \((Voix|Instrumental)\)\.mp3$' -and -not $_.Name.StartsWith('.') } | Sort-Object { Get-NaturalKey $_.FullName } | Select-Object -First 500)
    if (-not $files.Count) { return 'Aucun morceau (MP3, M4A, WAV, FLAC…) dans ce dossier' }
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($h in $history) { [void]$known.Add((Get-HistPath $h)) }
    $new = @($files | Where-Object { -not $known.Contains($_.FullName) } | ForEach-Object { $_.FullName })
    $script:fimp = @{ status = 'lecture'; n = [int]$script:fimp.n + 1; dir = $dir; name = (Split-Path $dir -Leaf); total = $files.Count; ids = @(); job = $null; paths = @($files | ForEach-Object { $_.FullName }) }
    if ($new.Count) { $script:fimp.job = Start-ProbeJob $new 'dossier' } else { Complete-FolderImport @() }
    return ''
}
function Complete-FolderImport($res) {
    [void](Add-LibEntries $res)
    $byPath = @{}; foreach ($h in $history) { $byPath[(Get-HistPath $h).ToLower()] = $h.id }
    $script:fimp.ids = @($script:fimp.paths | ForEach-Object { $byPath[$_.ToLower()] } | Where-Object { $_ })
    $script:fimp.status = 'fini'; $script:fimp.job = $null
}
function Update-FolderImport {
    $j = $script:fimp.job; if (-not $j -or $j.State -eq 'Running' -or $j.State -eq 'NotStarted') { return }
    $res = @(Receive-Job $j -ErrorAction SilentlyContinue | Where-Object { $_ -is [hashtable] })
    Remove-Job $j -Force -ErrorAction SilentlyContinue
    Complete-FolderImport $res
}

function Add-News([string]$t) { $script:newsN++; [void]$script:news.Add(@{ n = $script:newsN; text = $t }); while ($script:news.Count -gt 6) { $script:news.RemoveAt(0) } }

function Get-ListId([string]$u) { $m = [regex]::Match($u, '[?&]list=([\w-]+)'); if ($m.Success) { return $m.Groups[1].Value }; return '' }

function Start-PlaylistRead([string]$u, [string]$purpose) {
    $lid = Get-ListId $u
    $radio = $lid -match '^(RD|UL)'   # mix / radio générés par YouTube : sans fin, on se limite à 25 titres
    $a = @('--encoding', 'utf-8', '--flat-playlist', '--yes-playlist', '--no-warnings', '-I', $(if ($radio) { '1:25' } else { '1:500' }),
        '--print', 'playlist:[T]%(title)s', '--print', '[E]%(id)s|%(title)s')
    if ($script:settings.cookies -eq 'firefox') { $a += @('--cookies-from-browser', 'firefox') }
    $a += $(if ($lid) { "https://www.youtube.com/playlist?list=$lid" } else { $u })
    if ($radio -and $u -match '[?&]v=') { $a[-1] = $u }
    return @{ proc = (Start-Proc $YtDlp $a (Join-Path $Data "pl-$purpose.log")); lid = $lid; radio = $radio; log = (Join-Path $Data "pl-$purpose.log") }
}
function Read-PlaylistLog([string]$log) {
    $title = ''; $ids = New-Object System.Collections.ArrayList; $names = New-Object System.Collections.ArrayList
    foreach ($l in (Read-Shared $log)) {
        if ($l.StartsWith('[T]') -and -not $title) { $title = $l.Substring(3).Trim() }
        elseif ($l.StartsWith('[E]')) {
            $p = $l.Substring(3) -split '\|', 2
            if ($p[0] -match '^[\w-]{11}$' -and -not $ids.Contains($p[0])) { [void]$ids.Add($p[0]); [void]$names.Add($(if ($p.Count -gt 1) { $p[1] } else { '' })) }
        }
    }
    if ($title -eq 'NA') { $title = '' }
    return @{ title = $title; ids = @($ids); names = @($names) }
}

# =====================================================================
#  Deezer : on lit seulement la liste des titres (API publique, sans compte), puis chaque titre est cherché sur YouTube
# =====================================================================
$DeezerApi = $(if ($env:YTMP3_DEEZER_API) { $env:YTMP3_DEEZER_API } else { 'https://api.deezer.com' })
function Test-DeezerUrl([string]$u) { return $u -match '(deezer\.com/(\w{2}(-\w{2})?/)?(playlist|album)/\d+)|deezer\.page\.link/|link\.deezer\.com/|dzr\.page\.link/' }
function Start-DeezerRead([string]$u) {
    return Start-Job -ArgumentList $u, $DeezerApi -ScriptBlock {
        param($u, $api)
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
        function Get-J([string]$x) {
            $r = Invoke-WebRequest -UseBasicParsing -Uri $x -TimeoutSec 25
            return ([Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json)
        }
        try {
            $m = [regex]::Match($u, 'deezer\.com/(?:\w{2}(?:-\w{2})?/)?(playlist|album)/(\d+)')
            if (-not $m.Success) {
                # Lien court de partage (link.deezer.com, deezer.page.link) : on suit la redirection
                $r = Invoke-WebRequest -UseBasicParsing -Uri $u -MaximumRedirection 10 -TimeoutSec 25
                $fin = ''
                try { $fin = $r.BaseResponse.ResponseUri.AbsoluteUri } catch {}
                if (-not $fin) { try { $fin = $r.BaseResponse.RequestMessage.RequestUri.AbsoluteUri } catch {} }
                $m = [regex]::Match(($fin + ' ' + $r.Content), 'deezer\.com/(?:\w{2}(?:-\w{2})?/)?(playlist|album)/(\d+)')
                if (-not $m.Success) { return @{ ok = $false; error = 'Ce lien Deezer ne mène pas à une playlist ou un album.' } }
            }
            $type = $m.Groups[1].Value; $id = $m.Groups[2].Value
            $meta = Get-J "$api/$type/$id"
            if ($meta.error) {
                return @{ ok = $false; error = $(if ($type -eq 'playlist') { 'Playlist privée ou introuvable. Dans Deezer, rends-la publique (… > Rendre publique), puis recolle le lien.' } else { 'Album introuvable sur Deezer.' }) }
            }
            $cover0 = [string]$(if ($meta.cover_xl) { $meta.cover_xl } elseif ($meta.picture_xl) { $meta.picture_xl } else { '' })
            $tracks = New-Object System.Collections.ArrayList
            $next = "$api/$type/$id/tracks?limit=100&index=0"; $pages = 0
            while ($next -and $pages -lt 20) {
                $pg = Get-J $next; $pages++
                foreach ($t in @($pg.data)) {
                    if (-not $t -or -not $t.id) { continue }
                    $alb = $(if ($t.album -and $t.album.title) { [string]$t.album.title } elseif ($type -eq 'album') { [string]$meta.title } else { '' })
                    $cov = $(if ($t.album -and $t.album.cover_xl) { [string]$t.album.cover_xl } elseif ($type -eq 'album') { $cover0 } else { '' })
                    [void]$tracks.Add(@{ id = [string]$t.id; title = [string]$t.title; artist = [string]$t.artist.name; album = $alb; secs = [int]$t.duration; cover = $cov })
                }
                $next = [string]$pg.next
            }
            if (-not $tracks.Count) { return @{ ok = $false; error = 'Cette playlist Deezer est vide.' } }
            $artistName = ''; if ($type -eq 'album' -and $meta.artist) { $artistName = [string]$meta.artist.name }
            return @{ ok = $true; type = $type; id = $id; title = $(if ($artistName) { "$artistName – $($meta.title)" } else { [string]$meta.title }); url = "https://www.deezer.com/$type/$id"; tracks = @($tracks) }
        } catch {
            return @{ ok = $false; error = 'Impossible de joindre Deezer (connexion Internet ?). Réessaie dans un moment.' }
        }
    }
}
function Receive-DeezerRead($job) {
    $r = $null
    try { $r = @(Receive-Job $job -ErrorAction SilentlyContinue) | Where-Object { $_ -is [hashtable] } | Select-Object -Last 1 } catch {}
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    if (-not $r) { $r = @{ ok = $false; error = 'Lecture de la playlist Deezer impossible.' } }
    return $r
}
# Titres Deezer → file d'attente (déjà téléchargés ou déjà dans la file : ignorés)
function Add-DeezerTracks($tracks) {
    $auto = $script:settings.quality -eq 'auto'
    $quality = $(if ($auto) { 192 } else { [int]$script:settings.quality })
    $have = @{}
    foreach ($h in $history) { if ($h.dz) { $have[[string]$h.dz] = $true } }
    foreach ($q in $queue) { if ($q.dz) { $have[[string]$q.dz.id] = $true } }
    $n = 0
    foreach ($t in @($tracks)) {
        if (-not $t -or $have[[string]$t.id]) { continue }
        $have[[string]$t.id] = $true; $n++
        $sec = [int]$t.secs
        [void]$queue.Add([PSCustomObject]@{
            id = [guid]::NewGuid().ToString('N').Substring(0, 10); url = ''; quality = $quality
            status = 'attente'; progress = 0; title = [string]$t.title; uploader = [string]$t.artist; duration = $(if ($sec) { '{0}:{1:00}' -f [math]::Floor($sec / 60), ($sec % 60) } else { '' }); vid = ''; file = ''; error = ''
            attempt = 0; blocked = $false; auto = $auto; analysed = $false; phase = ''
            srcAbrRaw = ''; srcCodecRaw = ''; srcAbr = 0; srcCodec = ''; normalized = $false
            thumb = [string]$t.cover; seconds = $sec; rawArtist = ''; rawTrack = ''; cleanArtist = ''; cleanTitle = ''; cleaned = $false; trimmed = $false; chapters = $null
            dz = [PSCustomObject]@{ id = [string]$t.id; title = [string]$t.title; artist = [string]$t.artist; album = [string]$t.album; secs = $sec; cover = [string]$t.cover }
            resolveStep = 0; match = ''
        })
    }
    Start-Next
    return $n
}
# Choix de la bonne version sur YouTube : durée, artiste, mots du titre, et pas de live / remix / reprise non demandés
function ConvertTo-Words([string]$t) { return @((($t.ToLower().Normalize([Text.NormalizationForm]::FormD) -replace '\p{Mn}', '') -replace '[^\p{L}\p{N}]+', ' ').Trim() -split ' ' | Where-Object { $_.Length -ge 2 }) }
function Get-DeezerMatch($dz, [string]$log, [bool]$music) {
    $best = $null
    $want = ConvertTo-Words $dz.title
    $art = (ConvertTo-Words $dz.artist) -join ' '
    $bad = @('live', 'remix', 'cover', 'karaoke', 'instrumental', 'acoustic', 'acoustique', 'slowed', 'sped', 'reverb', 'nightcore', '8d', 'extended', 'hour', 'heure', 'reprise', 'tutorial', 'lesson')
    foreach ($l in (Read-Shared $log)) {
        if (-not $l.StartsWith('[R]')) { continue }
        $p = $l.Substring(3) -split '\|', 4
        if ($p.Count -lt 4 -or $p[0] -notmatch '^[\w-]{11}$') { continue }
        $ct = ConvertTo-Words ($p[3]); $ca = (ConvertTo-Words $p[2]) -join ' '
        $all = ' ' + (($ct -join ' ') + ' ' + $ca) + ' '
        $sc = 0
        $d = 0.0
        if ([double]::TryParse($p[1], [Globalization.NumberStyles]::Float, $Inv, [ref]$d) -and $d -gt 0 -and $dz.secs -gt 0) {
            $gap = [math]::Abs($d - $dz.secs)
            $sc += $(if ($gap -le 30) { 40 - $gap * 1.3 } else { -30 })
        } else { $sc += 12 }
        if ($want.Count) { $sc += 35 * (@($want | Where-Object { $all.Contains(' ' + $_ + ' ') }).Count / $want.Count) }
        if ($art -and ($all.Contains(' ' + $art + ' ') -or $ca.Contains($art))) { $sc += 25 }
        foreach ($w in $bad) { if ($ct -contains $w -and $want -notcontains $w) { $sc -= 30 } }
        if ($music) { $sc += 8 }
        if (-not $best -or $sc -gt $best.score) { $best = @{ id = $p[0]; score = $sc; title = $p[3] } }
    }
    return $best
}
# Pochette de l'album Deezer à la place de l'image YouTube
function Set-Mp3Cover([string]$mp3, [string]$coverUrl) {
    if (-not $coverUrl -or -not (Test-Path -LiteralPath $mp3)) { return }
    $jpg = Join-Path $Data 'pochette-deezer.jpg'; $tmp = $mp3 + '.pochette.mp3'
    try {
        $rq = [Net.HttpWebRequest]::Create($coverUrl); $rq.Timeout = 8000; $rq.ReadWriteTimeout = 8000
        $rs = $rq.GetResponse(); $st = $rs.GetResponseStream(); $fs = [IO.File]::Create($jpg)
        try { $st.CopyTo($fs) } finally { $fs.Close(); $rs.Close() }
        & $Ffmpeg -nostdin -v error -y -i $mp3 -i $jpg -map 0:a -map 1:0 -c copy -id3v2_version 3 -metadata:s:v 'title=Album cover' -metadata:s:v 'comment=Cover (front)' -disposition:v attached_pic $tmp 2>$null
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmp) -and (Get-Item -LiteralPath $tmp).Length -gt 10000) { Move-Item -LiteralPath $tmp -Destination $mp3 -Force }
    } catch { Write-LogOnce 'pochette Deezer' $_ }
    Remove-Item -LiteralPath $tmp, $jpg -Force -ErrorAction SilentlyContinue
}

function Start-PlInfo([string]$u) {
    if ($script:plProc) {
        if ($script:plProc.dz) { Stop-Job $script:plProc.job -ErrorAction SilentlyContinue; Remove-Job $script:plProc.job -Force -ErrorAction SilentlyContinue }
        elseif (-not $script:plProc.proc.HasExited) { try { $script:plProc.proc.Kill() } catch {} }
    }
    if (Test-DeezerUrl $u) {
        $script:plProc = @{ dz = $true; job = (Start-DeezerRead $u) }
        $script:pl = @{ status = 'lecture'; url = $u; listId = ''; radio = $false; single = $false; dz = $true }
        return
    }
    $script:plProc = Start-PlaylistRead $u 'info'
    $script:pl = @{ status = 'lecture'; url = $u; listId = $script:plProc.lid; radio = [bool]$script:plProc.radio; single = [bool]($u -match '[?&]v=[\w-]{11}') }
}
function Update-PlInfo {
    if (-not $script:plProc) { return }
    if ($script:plProc.dz) {
        if ($script:plProc.job.State -eq 'Running' -or $script:plProc.job.State -eq 'NotStarted') { return }
        $r = Receive-DeezerRead $script:plProc.job; $script:plProc = $null
        if (-not $r.ok) { $script:pl.status = 'erreur'; $script:pl.error = $r.error; return }
        $script:pl.title = $r.title; $script:pl.tracks = @($r.tracks); $script:pl.count = @($r.tracks).Count
        $script:pl.sample = @($r.tracks | Select-Object -First 5 | ForEach-Object { "$($_.artist) – $($_.title)" })
        $script:pl.listId = "dz:$($r.type):$($r.id)"; $script:pl.dzUrl = $r.url; $script:pl.dzType = $r.type
        $script:pl.followed = [bool](@($script:follows | Where-Object { $_.listId -eq $script:pl.listId }).Count)
        $script:pl.status = 'ok'
        return
    }
    if (-not $script:plProc.proc.HasExited) { return }
    $r = Read-PlaylistLog $script:plProc.log
    $script:pl.title = $(if ($r.title) { $r.title } elseif ($script:pl.radio) { 'Mix YouTube' } else { 'Playlist' })
    $script:pl.ids = $r.ids; $script:pl.count = $r.ids.Count
    $script:pl.sample = @($r.names | Select-Object -First 5)
    $script:pl.followed = [bool](@($script:follows | Where-Object { $_.listId -eq $script:pl.listId }).Count)
    $script:pl.status = $(if ($r.ids.Count) { 'ok' } else { 'erreur' })
    $script:plProc = $null
}

# Suivi : vérifie une playlist à la fois, au démarrage puis toutes les 6 h
$script:followQueue = New-Object System.Collections.ArrayList
$script:followRun = $null
$script:lastFollowCheck = (Get-Date).AddHours(-5.9)   # première vérification ~5 min après le lancement
function Start-FollowCheck { foreach ($f in $script:follows) { if (-not $script:followQueue.Contains($f.listId)) { [void]$script:followQueue.Add($f.listId) } }; $script:lastFollowCheck = Get-Date }
function Update-Follows {
    if (-not $script:follows.Count) { return }
    if (((Get-Date) - $script:lastFollowCheck).TotalHours -ge 6) { Start-FollowCheck }
    if ($script:followRun -and $script:followRun.dz) {
        if ($script:followRun.job.State -eq 'Running' -or $script:followRun.job.State -eq 'NotStarted') { return }
        $r = Receive-DeezerRead $script:followRun.job
        $f = @($script:follows | Where-Object { $_.listId -eq $script:followRun.lid })[0]
        if ($f -and $r.ok) {
            $seen = @($f.seen | ForEach-Object { [string]$_ })
            $new = @($r.tracks | Where-Object { $seen -notcontains [string]$_.id })
            if ($new.Count) {
                $n = Add-DeezerTracks $new
                $f.seen = @($seen + @($new | ForEach-Object { [string]$_.id }))
                if ($n) { Add-News ("$n nouveau" + $(if ($n -gt 1) { 'x titres' } else { ' titre' }) + " de « $($f.title) » (Deezer) ajouté" + $(if ($n -gt 1) { 's' } else { '' }) + ' à la file') }
            }
            $f.last = (Get-Date).ToString('dd/MM HH:mm')
            Save-Follows
        }
        $script:followRun = $null
    }
    if ($script:followRun) {
        if (-not $script:followRun.proc.HasExited) { return }
        $f = @($script:follows | Where-Object { $_.listId -eq $script:followRun.lid })[0]
        $r = Read-PlaylistLog $script:followRun.log
        if ($f -and $r.ids.Count) {
            $seen = @($f.seen)
            $new = @($r.ids | Where-Object { $seen -notcontains $_ })
            if ($new.Count) {
                Add-Urls @($new | ForEach-Object { "https://www.youtube.com/watch?v=$_" })
                $f.seen = @($seen + $new)
                Add-News ("$($new.Count) nouveau" + $(if ($new.Count -gt 1) { 'x titres' } else { ' titre' }) + " de « $($f.title) » ajouté" + $(if ($new.Count -gt 1) { 's' } else { '' }) + ' à la file')
            }
            $f.last = (Get-Date).ToString('dd/MM HH:mm')
            Save-Follows
        }
        Remove-Item -LiteralPath $script:followRun.log, ($script:followRun.log + '.err') -Force -ErrorAction SilentlyContinue
        $script:followRun = $null
    }
    if ($script:followQueue.Count -and (Get-SetupState) -eq 'pret') {
        $lid = $script:followQueue[0]; $script:followQueue.RemoveAt(0)
        $f = @($script:follows | Where-Object { $_.listId -eq $lid })[0]
        if ($f -and $f.dz) { $script:followRun = @{ dz = $true; lid = $lid; job = (Start-DeezerRead $f.url) } }
        elseif ($f) { $script:followRun = Start-PlaylistRead $f.url ('suivi-' + $lid) }
    }
}

# =====================================================================
#  Découpage d'une mixtape en morceaux (uniquement à la demande) — l'original n'est jamais modifié
# =====================================================================
$splitQueue = New-Object System.Collections.ArrayList
$script:splitCur = $null
function Find-Split($id) { foreach ($q in $splitQueue) { if ($q.id -eq $id) { return $q } }; return $null }
function Get-Seconds([string]$d) { $s = 0; foreach ($p in ($d -split ':')) { $s = $s * 60 + [int]$p }; return $s }

function Start-NextSplit {
    if ($script:splitCur -or $script:proc -or (Get-SetupState) -ne 'pret') { return }
    $it = $null; foreach ($q in $splitQueue) { if ($q.status -eq 'attente') { $it = $q; break } }
    if (-not $it) { return }
    $h = Find-Hist $it.id
    if (-not $h -or -not $h.vid) { $it.status = 'erreur'; $it.error = 'Seules les vidéos YouTube peuvent être découpées'; return }
    $it.tmp = Join-Path $Data ('split-' + $it.id)
    if (Test-Path -LiteralPath $it.tmp) { Remove-Item -LiteralPath $it.tmp -Recurse -Force }
    [void](New-Item -ItemType Directory -Path $it.tmp)
    $u = 'https://www.youtube.com/watch?v=' + $h.vid
    $it.status = 'analyse'
    $a = @('--encoding', 'utf-8', '--no-playlist', '--skip-download', '--print', '[C]%(chapters)j', $u)
    if ($script:settings.cookies -eq 'firefox') { $a += @('--cookies-from-browser', 'firefox') }
    $it.proc = Start-Proc $YtDlp $a (Join-Path $it.tmp 'info.log')
    $script:splitCur = $it
}

function Update-Split {
    if (-not $script:splitCur) { Start-NextSplit; return }
    $it = $script:splitCur; $h = Find-Hist $it.id
    $fail = { param($m) $it.status = 'erreur'; $it.error = $m; Remove-Item -LiteralPath $it.tmp -Recurse -Force -ErrorAction SilentlyContinue; $script:splitCur = $null }
    if ($it.status -eq 'analyse') {
        if (-not $it.proc.HasExited) { return }
        $line = (Read-Shared (Join-Path $it.tmp 'info.log')) | Where-Object { $_.StartsWith('[C]') } | Select-Object -First 1
        $ch = @()
        if ($line -and $line -notmatch '^\[C\](null|NA)\s*$') { try { $ch = @($line.Substring(3) | ConvertFrom-Json) } catch {} }
        if ($ch.Count -lt 2) { & $fail 'Cette vidéo n''a pas de chapitres : découpage impossible'; return }
        $it.chapters = $ch; $it.total = $ch.Count
        $h | Add-Member -NotePropertyName chapters -NotePropertyValue $ch.Count -Force; Save-History
        # Téléchargement de la version complète puis découpe par chapitres (yt-dlp), dans un dossier temporaire
        $it.status = 'telechargement'; $it.progress = 0
        $a = @('--encoding', 'utf-8', '--newline', '--progress', '--no-playlist', '-f', 'bestaudio/best', '--ffmpeg-location', $Bin,
            '-x', '--audio-format', 'mp3', '--audio-quality', ('{0}K' -f [int]$h.quality), '--split-chapters',
            '--progress-template', 'download:[P]%(progress.downloaded_bytes)s/%(progress.total_bytes,progress.total_bytes_estimate)s',
            '-o', (Join-Path $it.tmp 'complet.%(ext)s'), '-o', ('chapter:' + (Join-Path $it.tmp '%(section_number)03d.%(ext)s')))
        if ($script:settings.normalize) { $a += @('--postprocessor-args', 'ExtractAudio:-af loudnorm=I=-14:TP=-1.5:LRA=11 -ar 44100') }
        if ($script:settings.cookies -eq 'firefox') { $a += @('--cookies-from-browser', 'firefox') }
        $a += ('https://www.youtube.com/watch?v=' + $h.vid)
        $it.proc = Start-Proc $YtDlp $a (Join-Path $it.tmp 'dl.log')
        return
    }
    if ($it.status -eq 'telechargement') {
        foreach ($l in (Read-Shared (Join-Path $it.tmp 'dl.log'))) {
            if ($l.StartsWith('[P]')) { $n = $l.Substring(3) -split '/'; $d = 0.0; $t = 0.0
                if ($n.Count -gt 1 -and [double]::TryParse($n[0], [Globalization.NumberStyles]::Float, $Inv, [ref]$d) -and [double]::TryParse($n[1], [Globalization.NumberStyles]::Float, $Inv, [ref]$t) -and $t -gt 0) { $it.progress = [math]::Min(100, [math]::Round($d * 100 / $t)) } }
        }
        if (-not $it.proc.HasExited) { return }
        $files = @(Get-ChildItem -LiteralPath $it.tmp -Filter '???.mp3' | Sort-Object Name)
        if ($it.proc.ExitCode -ne 0 -or $files.Count -lt 2) {
            $err = (Read-Shared (Join-Path $it.tmp 'dl.log.err')) | Where-Object { $_ -match 'ERROR' } | Select-Object -Last 1
            & $fail $(if ($err) { ($err -replace '^.*?ERROR:\s*', '') } else { 'Le découpage a échoué' }); return
        }
        $it.files = $files; $it.done = 0; $it.status = 'decoupe'
        $base = [IO.Path]::GetDirectoryName((Get-HistPath $h))
        $it.dest = Join-Path $base (Get-SafeName ($h.title + ' (découpé)'))
        if (-not (Test-Path -LiteralPath $it.dest)) { [void](New-Item -ItemType Directory -Path $it.dest) }
        $it.cover = Join-Path $it.tmp 'cover.jpg'
        & $Ffmpeg -y -loglevel error -i (Get-HistPath $h) -an -c:v copy $it.cover 2>$null
        if (-not (Test-Path -LiteralPath $it.cover)) { $it.cover = $null }
        return
    }
    if ($it.status -eq 'decoupe') {
        # Un morceau par passage de boucle : titre, artiste, album, numéro de piste et pochette
        $i = $it.done
        if ($i -lt $it.files.Count) {
            $c = $it.chapters[[math]::Min($i, $it.chapters.Count - 1)]
            $cm = Get-CleanMeta ([string]$c.title) $h.uploader '' ''
            if (-not $cm[1]) { $cm = @($h.uploader, "Partie $($i + 1)") }
            $name = Get-SafeName ('{0:00} - {1} - {2}' -f ($i + 1), $cm[0], $cm[1])
            $out = Join-Path $it.dest ($name + '.mp3')
            $a = @('-y', '-loglevel', 'error', '-i', $it.files[$i].FullName)
            if ($it.cover) { $a += @('-i', $it.cover, '-map', '0:a', '-map', '1:v') } else { $a += @('-map', '0:a') }
            $a += @('-c', 'copy', '-id3v2_version', '3', '-map_metadata', '-1',
                '-metadata', "title=$($cm[1])", '-metadata', "artist=$($cm[0])", '-metadata', "album=$($h.title)", '-metadata', ("track={0}/{1}" -f ($i + 1), $it.files.Count), $out)
            & $Ffmpeg @a 2>$null
            if (Test-Path -LiteralPath $out) {
                $fi = Get-Item -LiteralPath $out
                $secs = [double]$c.end_time - [double]$c.start_time
                [void]$history.Insert(0, [PSCustomObject]@{
                    id = [guid]::NewGuid().ToString('N').Substring(0, 10); vid = $h.vid; title = $cm[1]; uploader = $cm[0]
                    duration = ('{0}:{1:00}' -f [math]::Floor($secs / 60), [math]::Floor($secs % 60)); file = $fi.Name; path = $fi.FullName
                    size = $fi.Length; quality = $h.quality; srcAbr = $h.srcAbr; srcCodec = $h.srcCodec; thumb = $h.thumb
                    normalized = [bool]$script:settings.normalize; trimmed = $false; cleaned = $true; fromMix = $h.title; part = $i + 1
                    date = (Get-Date).ToString('dd/MM/yyyy HH:mm')
                })
            }
            $it.done++
            return
        }
        Save-History
        Add-News ("« $($h.title) » découpé en $($it.done) morceaux")
        $h | Add-Member -NotePropertyName splitDir -NotePropertyValue $it.dest -Force; Save-History
        Remove-Item -LiteralPath $it.tmp -Recurse -Force -ErrorAction SilentlyContinue
        $splitQueue.Remove($it); $script:splitCur = $null
    }
}

# =====================================================================
#  Export vers une clé USB / un dossier (copie en arrière-plan)
# =====================================================================
$script:exp = @{ status = 'vide' }
$script:expJob = $null
function Start-Export($ids, [string]$dest, [bool]$numbered, [bool]$ascii) {
    if (-not (Test-Path -LiteralPath $dest)) { return 'Dossier de destination introuvable' }
    $list = @(); $n = 0; $total = [int64]0
    foreach ($id in $ids) {
        $h = Find-Hist ([string]$id); if (-not $h) { continue }
        $p = Get-HistPath $h; if (-not (Test-Path -LiteralPath $p)) { continue }
        $n++; $total += (Get-Item -LiteralPath $p).Length
        $list += , @($p, [string]$n)
    }
    if (-not $list.Count) { return 'Aucun titre à copier' }
    try {
        $drv = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $dest).Path))
        if ($drv.AvailableFreeSpace -lt $total + 1MB) { return ('Pas assez de place : il faut {0} Mo, il reste {1} Mo' -f [math]::Ceiling($total / 1MB), [math]::Floor($drv.AvailableFreeSpace / 1MB)) }
    } catch {}
    $prog = Join-Path $Data 'export.progress'
    Set-Content -LiteralPath $prog -Value '0'
    $script:exp = @{ status = 'copie'; done = 0; total = $list.Count; dest = $dest; error = '' }
    $script:expJob = Start-Job -ArgumentList $list, $dest, $numbered, $ascii, $prog -ScriptBlock {
        param($list, $dest, $numbered, $ascii, $prog)
        $width = [math]::Max(2, ([string]$list.Count).Length)
        $i = 0
        foreach ($e in $list) {
            $src = $e[0]; $i++
            $name = [IO.Path]::GetFileNameWithoutExtension($src)
            if ($ascii) {   # vieux autoradios : sans accents ni caractères spéciaux
                $name = -join ($name.Normalize([Text.NormalizationForm]::FormD).ToCharArray() | Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })
                $name = ($name -replace '[^\x20-\x7E]', '_') -replace '_{2,}', '_'
            }
            if ($numbered) { $name = ([string]$i).PadLeft($width, '0') + ' - ' + ($name -replace '^\d{1,3} - ', '') }
            $name = $name -replace '[<>:"/\\|?*]', '' 
            if ($name.Length -gt 120) { $name = $name.Substring(0, 120).Trim() }
            [IO.File]::Copy($src, (Join-Path $dest ($name + '.mp3')), $true)
            Set-Content -LiteralPath $prog -Value $i
        }
    }
    return ''
}
function Update-Export {
    $j = $script:expJob; if (-not $j) { return }
    try { $script:exp.done = [int](Get-Content -LiteralPath (Join-Path $Data 'export.progress') -Raw) } catch {}
    if ($j.State -eq 'Running') { return }
    if ($j.State -eq 'Completed') { $script:exp.status = 'fini'; $script:exp.done = $script:exp.total; Add-News ("$($script:exp.total) titre" + $(if ($script:exp.total -gt 1) { 's copiés' } else { ' copié' }) + " dans $($script:exp.dest)") }
    else {
        $script:exp.status = 'erreur'
        try { $script:exp.error = $j.ChildJobs[0].JobStateInfo.Reason.Message } catch {}
        if (-not $script:exp.error) { $script:exp.error = 'Copie interrompue (clé retirée ?)' }
    }
    Remove-Job $j -Force -ErrorAction SilentlyContinue; $script:expJob = $null
}

function Add-Urls($urls) {
    $auto = $script:settings.quality -eq 'auto'
    $quality = 192
    if (-not $auto) { $quality = [int]$script:settings.quality }
    foreach ($u in @($urls)) {
        $u = ([string]$u).Trim()
        if ($u -match '^https?://[^\s"]+$') {
            [void]$queue.Add([PSCustomObject]@{
                id = [guid]::NewGuid().ToString('N').Substring(0, 10); url = $u; quality = $quality
                status = 'attente'; progress = 0; title = ''; uploader = ''; duration = ''; vid = ''; file = ''; error = ''
                attempt = 0; blocked = $false; auto = $auto; analysed = $false; phase = ''
                srcAbrRaw = ''; srcCodecRaw = ''; srcAbr = 0; srcCodec = ''; normalized = $false
                thumb = ''; seconds = 0; rawArtist = ''; rawTrack = ''; cleanArtist = ''; cleanTitle = ''; cleaned = $false; trimmed = $false; chapters = $null
            })
        }
    }
    Start-Next
}

# =====================================================================
#  Mode Mixtape : enchaînement calé de tout un dossier, rendu en un seul MP3 avec effets sound system
# =====================================================================
$SonsDir = Join-Path $Data 'sons'
# Effets synthétisés par YT MP3 (aucun sample extérieur) : source aevalsrc + traitement
# Bruitages intégrés : uniquement ceux gardés sur les pads (les autres sons viennent de « Sons perso »)
$Sounds = [ordered]@{
    laser    = @{ label = 'Laser'; src = 'aevalsrc=st(0\,ld(0)+2*PI*(180+3200*exp(-14*mod(t\,0.21)))/44100)\;0.35*sin(ld(0))*exp(-6*mod(t\,0.21))*lt(t\,0.84):d=1.2:s=44100'; af = 'aecho=0.6:0.5:210:0.3' }
    rewind   = @{ label = 'Rewind'; src = 'aevalsrc=st(0\,ld(0)+2*PI*(140*pow(2\,4.2*t/1.3))/44100)\;lt(t\,1.3)*(0.3*tanh(3*sin(ld(0)))+0.25*(random(9)*2-1)*(0.5+0.5*sin(ld(0)*0.25)))*min(1\,t*12)*min(1\,(1.3-t)*8):d=1.5:s=44100'; af = 'bandpass=f=1800:width_type=q:w=0.5' }
}
$AudioExt = @('.mp3', '.m4a', '.aac', '.wav', '.flac', '.ogg', '.opus', '.wma')
function Get-UserSoundsDir { return (Join-Path (Get-Out) 'Sons perso') }
# Fabrication des bruitages en arrière-plan (jamais dans le moteur : il ne doit pas se figer)
$script:sndJob = $null
function Initialize-Sounds {
    if (-not (Test-Path -LiteralPath $SonsDir)) { [void](New-Item -ItemType Directory -Path $SonsDir) }
    if ($script:sndJob) { return }
    $todo = @(foreach ($k in $Sounds.Keys) { if (-not (Test-Path -LiteralPath (Join-Path $SonsDir "$k.wav"))) { , @($k, $Sounds[$k].src, $Sounds[$k].af) } })
    if (-not $todo.Count) { return }
    $script:sndJob = Start-Job -ArgumentList $Ffmpeg, $SonsDir, (ConvertTo-Json -InputObject $todo -Compress) -ScriptBlock {
        param($ffmpeg, $dir, $json)
        $list = $json | ConvertFrom-Json
        foreach ($it in $list) {
            $tmp = Join-Path $dir ($it[0] + '.tmp.wav')
            & $ffmpeg -nostdin -v error -y -f lavfi -i $it[1] -af ($it[2] + ',apad=pad_dur=0.5,loudnorm=I=-16:TP=-1.5:LRA=20,aresample=44100') -ac 2 -c:a pcm_s16le $tmp 2>$null
            if (Test-Path -LiteralPath $tmp) { Move-Item -LiteralPath $tmp -Destination (Join-Path $dir ($it[0] + '.wav')) -Force }
        }
    }
}
function Update-SoundGen { $j = $script:sndJob; if ($j -and $j.State -ne 'Running') { Remove-Job $j -Force -ErrorAction SilentlyContinue; $script:sndJob = $null } }
# Traitements « sound system » pour les voix (voix Windows ou ta voix au micro)
$VoiceFx = [ordered]@{
    sound = 'asetrate=44100*0.9,aresample=44100,highpass=f=110,acompressor=threshold=-22dB:ratio=4:attack=5:release=90,volume=7dB,asoftclip=type=tanh,aecho=0.8:0.72:330|660:0.45|0.28,apad=pad_dur=1.3'
    megaphone = 'highpass=f=450,lowpass=f=3300,acompressor=threshold=-24dB:ratio=6:attack=3:release=60,volume=12dB,asoftclip=type=hard,aecho=0.7:0.5:90|180:0.35|0.2,apad=pad_dur=0.6'
    grosse = 'asetrate=44100*0.8,aresample=44100,highpass=f=80,acompressor=threshold=-22dB:ratio=3:attack=8:release=120,volume=5dB,aecho=0.8:0.85:60|140|260|420:0.5|0.4|0.3|0.2,apad=pad_dur=1.2'
    naturel = 'highpass=f=80,acompressor=threshold=-24dB:ratio=3:attack=5:release=90,apad=pad_dur=0.3'
}
function Get-VoiceChain([string]$preset) {
    $fx = $VoiceFx[$preset]; if (-not $fx) { $fx = $VoiceFx['sound'] }
    $trim = 'silenceremove=start_periods=1:start_threshold=-42dB,areverse,silenceremove=start_periods=1:start_threshold=-42dB,areverse'
    return "$trim,$fx,loudnorm=I=-15:TP=-1.2:LRA=15,aresample=44100"
}
# Cris d'ambiance créés avec la voix de Windows (anglais si une voix anglaise est installée, sinon écriture phonétique)
$Shouts = @()   # cris en voix Windows retirés (non gardés sur les pads)
$script:voiceJob = $null; $script:voiceState = ''
function Start-VoiceGen {
    if (-not $Shouts.Count) { $script:voiceState = 'pret'; return }
    if ($script:voiceJob -or (Test-Path -LiteralPath (Join-Path $SonsDir 'voix-ok.txt')) -or $script:voiceState -eq 'erreur') { return }
    $items = ConvertTo-Json -InputObject @($Shouts | ForEach-Object { , @($_[0], $_[2], $_[3]) }) -Compress
    $script:voiceState = 'preparation'
    $script:voiceJob = Start-Job -ArgumentList $Ffmpeg, $SonsDir, $items, (Get-VoiceChain 'sound') -ScriptBlock {
        param($ffmpeg, $dir, $itemsJson, $chain)
        Add-Type -AssemblyName System.Speech
        $s = New-Object System.Speech.Synthesis.SpeechSynthesizer
        $vs = @($s.GetInstalledVoices() | Where-Object { $_.Enabled } | ForEach-Object { $_.VoiceInfo })
        if (-not $vs.Count) { throw 'Aucune voix Windows installée' }
        $v = @($vs | Where-Object { $_.Culture.Name -like 'en-*' } | Sort-Object { [int]($_.Gender -ne 'Male') })[0]
        $fr = -not $v
        if ($fr) { $v = @($vs | Sort-Object { [int]($_.Gender -ne 'Male') })[0] }
        $s.SelectVoice($v.Name); $s.Rate = 1; $s.Volume = 100
        $list = $itemsJson | ConvertFrom-Json   # (PowerShell 5.1 : ne pas entourer de @(), le tableau resterait groupé)
        foreach ($it in $list) {
            $raw = Join-Path $dir ($it[0] + '-brut.wav')
            $s.SetOutputToWaveFile($raw); [void]$s.Speak($(if ($fr) { $it[2] } else { $it[1] })); $s.SetOutputToNull()
            & $ffmpeg -nostdin -v error -y -i $raw -af $chain -ac 2 -c:a pcm_s16le (Join-Path $dir ($it[0] + '.wav')) 2>$null
            Remove-Item -LiteralPath $raw -Force -ErrorAction SilentlyContinue
        }
        Set-Content -LiteralPath (Join-Path $dir 'voix-ok.txt') -Value $v.Name -Encoding UTF8
    }
}
function Update-VoiceGen {
    $j = $script:voiceJob; if (-not $j -or $j.State -eq 'Running') { return }
    if ($j.State -eq 'Completed') { $script:voiceState = 'pret' }
    else { $script:voiceState = 'erreur'; try { Write-Log ('Voix Windows indisponibles : ' + $j.ChildJobs[0].JobStateInfo.Reason.Message) } catch {} }
    Remove-Job $j -Force -ErrorAction SilentlyContinue; $script:voiceJob = $null
}
$script:imp = @{ status = 'vide'; done = 0; total = 0; pack = ''; error = '' }
$script:impJob = $null
function Start-PackImport([string[]]$paths) {
    if ($script:impJob) { return 'Un import est déjà en cours' }
    $paths = @($paths | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    if (-not $paths.Count) { return 'Rien à importer' }
    $first = $paths[0]
    $pack = Get-SafeName $(if ((Test-Path -LiteralPath $first -PathType Container) -or $first -match '\.zip$') { [IO.Path]::GetFileNameWithoutExtension($first.TrimEnd('\')) } else { 'Sons importés' })
    $pack = ($pack -replace '[-_]+', ' ' -replace '\s+(MP3|WAV|mp3|wav)$', '' -replace '\s{2,}', ' ').Trim(); if (-not $pack) { $pack = 'Pack' }
    $dest = Join-Path (Get-UserSoundsDir) $pack
    $prog = Join-Path $Data 'import.progress'; Set-Content -LiteralPath $prog -Value '0/0'
    $script:imp = @{ status = 'import'; done = 0; total = 0; pack = $pack; error = '' }
    $script:impJob = Start-Job -ArgumentList $Ffmpeg, ($paths -join '|'), $dest, $prog, (Join-Path $Data 'import-tmp'), ($AudioExt -join '|') -ScriptBlock {
        param($ffmpeg, $pathsJoined, $dest, $prog, $tmp, $extJoined)
        $exts = $extJoined -split '\|'
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        [void](New-Item -ItemType Directory -Path $tmp -Force)
        $files = New-Object System.Collections.ArrayList
        foreach ($pth in ($pathsJoined -split '\|')) {
            if ($pth -match '\.zip$') {
                $x = Join-Path $tmp ([guid]::NewGuid().ToString('N').Substring(0, 6))
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                [IO.Compression.ZipFile]::ExtractToDirectory($pth, $x)
                foreach ($f in Get-ChildItem -LiteralPath $x -File -Recurse) { if ($exts -contains $f.Extension.ToLower() -and $f.FullName -notmatch '__MACOSX') { [void]$files.Add($f.FullName) } }
            } elseif (Test-Path -LiteralPath $pth -PathType Container) {
                foreach ($f in Get-ChildItem -LiteralPath $pth -File -Recurse) { if ($exts -contains $f.Extension.ToLower()) { [void]$files.Add($f.FullName) } }
            } else { [void]$files.Add($pth) }
        }
        if (-not $files.Count) { throw 'Aucun son trouvé dans ce pack' }
        if ($files.Count -gt 300) { $files = $files.GetRange(0, 300) }
        [void](New-Item -ItemType Directory -Path $dest -Force)
        $i = 0
        foreach ($f in $files) {
            $i++
            $name = ([IO.Path]::GetFileNameWithoutExtension($f) -replace '[<>:"/\\|?*]', '').Trim(); if (-not $name) { $name = "Son $i" }
            $out = Join-Path $dest ($name + '.wav'); $k = 2
            while (Test-Path -LiteralPath $out) { $out = Join-Path $dest ("$name ($k).wav"); $k++ }
            # Volume harmonisé (tous les sons au même niveau perçu), silence de début retiré, 44,1 kHz stéréo
            & $ffmpeg -nostdin -v error -y -i $f -vn -af 'silenceremove=start_periods=1:start_threshold=-50dB,loudnorm=I=-16:TP=-1.5:LRA=20,aresample=44100' -ac 2 -c:a pcm_s16le $out 2>$null
            Set-Content -LiteralPath $prog -Value "$i/$($files.Count)"
        }
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    return ''
}
function Update-PackImport {
    $j = $script:impJob; if (-not $j) { return }
    try { $pp = (Get-Content -LiteralPath (Join-Path $Data 'import.progress') -Raw) -split '/'; $script:imp.done = [int]$pp[0]; $script:imp.total = [int]$pp[1] } catch {}
    if ($j.State -eq 'Running') { return }
    if ($j.State -eq 'Completed') { $script:imp.status = 'fini'; Add-News ("$($script:imp.done) sons importés dans « $($script:imp.pack) »") }
    else { $script:imp.status = 'erreur'; try { $script:imp.error = $j.ChildJobs[0].JobStateInfo.Reason.Message } catch {}; if (-not $script:imp.error) { $script:imp.error = 'Import impossible' } }
    Remove-Job $j -Force -ErrorAction SilentlyContinue; $script:impJob = $null
}

# Ta voix au micro : enregistrement brut gardé pour pouvoir changer d'effet avant de l'enregistrer
$script:voixRaw = Join-Path $Data 'voix-brute.webm'   # micro (webm) ou texte lu par Windows (wav)
function Invoke-VoiceFx([string]$preset) {
    $raw = $script:voixRaw; $out = Join-Path $Data 'voix-apercu.wav'
    if (-not (Test-Path -LiteralPath $raw)) { return 'Aucun enregistrement' }
    & $Ffmpeg -nostdin -v error -y -i $raw -vn -af (Get-VoiceChain $preset) -ac 2 -c:a pcm_s16le $out 2>$null
    if (-not (Test-Path -LiteralPath $out) -or (Get-Item -LiteralPath $out).Length -lt 2000) { return 'Rien d''audible dans l''enregistrement : parle plus près du micro' }
    return ''
}

# Dubplates parlées : le texte tapé est lu par une voix Windows (hors ligne), puis passe dans les effets sound system
$script:ttsVoices = $null; $script:ttsJob = $null; $script:tts = @{ state = 'vide'; error = '' }
function Get-TtsVoices {
    if ($null -ne $script:ttsVoices) { return $script:ttsVoices }
    $l = @()
    try {
        Add-Type -AssemblyName System.Speech -ErrorAction Stop
        $s = New-Object System.Speech.Synthesis.SpeechSynthesizer
        $l = @($s.GetInstalledVoices() | Where-Object { $_.Enabled } | ForEach-Object {
            $v = $_.VoiceInfo
            @{ name = $v.Name; lang = $v.Culture.Name; male = ([string]$v.Gender -eq 'Male') }
        })
        $s.Dispose()
    } catch { Write-LogOnce 'Voix Windows' $_ }
    if (-not $l.Count -and $env:YTMP3_TTS_TEST) { $l = @(@{ name = 'Voix de test'; lang = 'en-US'; male = $true }) }
    $script:ttsVoices = $l
    return $l
}
function Start-Tts([string]$text, [string]$voice, [int]$rate) {
    if ($script:ttsJob) { return 'Une voix est déjà en préparation' }
    $text = ($text -replace '\s+', ' ').Trim()
    if (-not $text) { return 'Écris d''abord le texte à dire' }
    if ($text.Length -gt 200) { $text = $text.Substring(0, 200) }
    $out = Join-Path $Data 'voix-tts.wav'; Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    $script:tts = @{ state = 'preparation'; error = '' }
    $script:ttsJob = Start-Job -ArgumentList $Ffmpeg, $out, $text, $voice, ([math]::Max(-10, [math]::Min(10, $rate))), ([string]$env:YTMP3_TTS_TEST) -ScriptBlock {
        param($ffmpeg, $out, $text, $voice, $rate, $fake)
        if ($fake) { & $ffmpeg -nostdin -v error -y -f lavfi -i 'sine=f=330:d=1.2' -ac 1 $out 2>$null; return }
        Add-Type -AssemblyName System.Speech
        $s = New-Object System.Speech.Synthesis.SpeechSynthesizer
        if ($voice) { try { $s.SelectVoice($voice) } catch {} }
        $s.Rate = $rate; $s.Volume = 100
        $s.SetOutputToWaveFile($out); [void]$s.Speak($text); $s.SetOutputToNull(); $s.Dispose()
    }
    return ''
}
function Update-Tts([string]$preset) {
    $j = $script:ttsJob; if (-not $j -or $j.State -eq 'Running' -or $j.State -eq 'NotStarted') { return }
    $out = Join-Path $Data 'voix-tts.wav'
    if ($j.State -eq 'Completed' -and (Test-Path -LiteralPath $out) -and (Get-Item -LiteralPath $out).Length -gt 1000) {
        $script:voixRaw = $out
        $err = Invoke-VoiceFx $preset
        $script:tts = @{ state = $(if ($err) { 'erreur' } else { 'pret' }); error = $err }
    } else {
        $m = ''; try { $m = $j.ChildJobs[0].JobStateInfo.Reason.Message } catch {}
        if ($m) { Write-Log ('Voix Windows : ' + $m) }
        $script:tts = @{ state = 'erreur'; error = 'La voix Windows n''a rien produit : vérifie qu''une voix est installée (Paramètres Windows > Heure et langue > Voix)' }
    }
    Remove-Job $j -Force -ErrorAction SilentlyContinue; $script:ttsJob = $null
}

function Get-SoundList {
    Initialize-Sounds
    Start-VoiceGen
    $l = @(foreach ($k in $Sounds.Keys) { if (Test-Path -LiteralPath (Join-Path $SonsDir "$k.wav")) { @{ id = $k; label = $Sounds[$k].label; user = $false } } })
    foreach ($v in $Shouts) { if (Test-Path -LiteralPath (Join-Path $SonsDir ($v[0] + '.wav'))) { $l += @{ id = $v[0]; label = $v[1]; user = $false; voice = $true } } }
    $ud = Get-UserSoundsDir
    if (Test-Path -LiteralPath $ud) {
        $base = (Get-Item -LiteralPath $ud).FullName.TrimEnd('\') + '\'
        $l += @(Get-ChildItem -LiteralPath $ud -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $AudioExt -contains $_.Extension.ToLower() } |
            Sort-Object @{ e = { $_.DirectoryName } }, Name | Select-Object -First 300 |
            ForEach-Object {
                $rel = $_.FullName.Substring([math]::Min($base.Length, $_.FullName.Length))
                $lab = ([IO.Path]::GetFileNameWithoutExtension($_.Name) -replace '[_]+', ' ' -replace '^\s*\d{1,3}\s*[-.)]?\s*', '').Trim()
                @{ id = 'u:' + ($rel -replace '\\', '/'); label = $(if ($lab) { $lab } else { $_.BaseName }); user = $true; pack = $(if ($rel.Contains('\')) { $rel.Split('\')[0] } else { '' }) }
            })
    }
    return $l
}
function Get-SoundPath([string]$sid) {
    if ($sid.StartsWith('u:')) {
        $n = $sid.Substring(2) -replace '/', '\'
        if ($n -match ':|\.\.' -or $n.StartsWith('\')) { return $null }   # pas de sortie du dossier « Sons perso »
        return (Join-Path (Get-UserSoundsDir) $n)
    }
    if ($Sounds.Contains($sid)) { return (Join-Path $SonsDir "$sid.wav") }
    if ($sid -match '^voix-[a-z]+$') { return (Join-Path $SonsDir "$sid.wav") }
    if ($sid -eq 'apercu') { return (Join-Path $Data 'voix-apercu.wav') }
    return $null
}

# Fichiers d'un dossier : identifiant stable (chemin + taille + date) pour garder l'analyse en mémoire
$script:mxFiles = @{}
function Register-MxFile([IO.FileInfo]$fi) {
    $md5 = [Security.Cryptography.MD5]::Create()
    $h = -join ($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($fi.FullName + '|' + $fi.Length + '|' + $fi.LastWriteTimeUtc.Ticks)) | Select-Object -First 6 | ForEach-Object { $_.ToString('x2') })
    $id = 'm' + $h
    $script:mxFiles[$id] = $fi.FullName
    $n = [IO.Path]::GetFileNameWithoutExtension($fi.Name) -replace '^\d{1,3}\s*[-._)]\s*', ''
    $artist = ''; $title = $n
    $m = [regex]::Match($n, '^(.+?)\s+[-–—]\s+(.+)$')
    if ($m.Success) { $artist = $m.Groups[1].Value.Trim(); $title = $m.Groups[2].Value.Trim() }
    if (-not $artist) { $artist = $fi.Directory.Name }
    return @{ id = $id; kind = 'm'; path = $fi.FullName; title = $title; artist = $artist; size = $fi.Length }
}
function Get-MxPath($src) {
    switch ([string]$src.kind) {
        'h' { $h = Find-Hist ([string]$src.id); if ($h) { return (Get-HistPath $h) } }
        'm' { return $script:mxFiles[[string]$src.id] }
        's' { return (Get-SoundPath ([string]$src.id)) }
    }
    return $null
}

# Rendu : un « clip » par morceau / effet, placés et transformés dans un seul graphe ffmpeg
$script:mx = @{ status = 'vide' }
$script:mxRun = $null
$script:ffMajor = $null
function Get-FfMajor {
    if ($null -eq $script:ffMajor) {
        $script:ffMajor = 99   # versions « master » (N-xxxxx) : options récentes
        try { $v = (& $Ffmpeg -version 2>$null | Select-Object -First 1); $m = [regex]::Match([string]$v, 'version (\d+)\.'); if ($m.Success) { $script:ffMajor = [int]$m.Groups[1].Value } } catch {}
    }
    return $script:ffMajor
}
function F([double]$x) { return $x.ToString('0.######', $Inv) }

function Start-MxRender($plan, [bool]$preview) {
    if ($script:mxRun) { return 'Un rendu est déjà en cours' }
    $clips = @($plan.clips)
    if (-not $clips.Count) { return 'Rien à mixer' }
    $dir = Join-Path $Data 'mixtape'
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir) }
    $inputs = New-Object System.Collections.ArrayList
    $lines = New-Object System.Collections.ArrayList
    $labels = ''
    $n = 0
    foreach ($c in $clips) {
        $path = Get-MxPath $c.src
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return "Fichier introuvable : $($c.src.id)" }
        [void]$inputs.Add($path)
        $f = "[$($n):a]"
        $parts = @()
        if ($null -ne $c.in -and $null -ne $c.out) { $parts += ('atrim=start={0}:end={1}' -f (F $c.in), (F $c.out)) }
        $parts += 'asetpts=PTS-STARTPTS'
        $parts += 'aformat=sample_fmts=fltp:sample_rates=44100:channel_layouts=stereo'
        if ($c.rev) { $parts += 'areverse' }
        if ($c.speed -and [double]$c.speed -ne 1) { $parts += ('asetrate={0},aresample=44100' -f (F (44100 * [double]$c.speed))) }
        $cm = @(); if ($c.cmds) { $cm = @($c.cmds | Where-Object { $null -ne $_ }) }
        if ($cm.Count -or ($c.r0 -and [double]$c.r0 -ne 1)) {
            if ($cm.Count) { $parts += ("asendcmd=c='" + ((@($cm | ForEach-Object { '{0} atempo@t{1} tempo {2}' -f (F $_[0]), $n, (F $_[1]) })) -join ';') + "'") }
            $r0 = $(if ($c.r0) { [double]$c.r0 } else { 1 })
            $parts += ('atempo@t{0}={1}' -f $n, (F $r0))
        }
        if ($c.gain) { $parts += ('volume={0}dB' -f (F $c.gain)) }
        if ($c.echo) { $parts += ('apad=pad_dur={0},aecho=0.8:0.75:{1}|{2}|{3}:0.55|0.35|0.2' -f (F ([double]$c.echo.d * 5 / 1000)), (F $c.echo.d), (F (2 * [double]$c.echo.d)), (F (3 * [double]$c.echo.d))) }
        if ($c.fin) { $parts += ('afade=t=in:st={0}:d={1}:curve=qsin' -f (F $c.fin[0]), (F ([math]::Max(0.005, [double]$c.fin[1])))) }
        if ($c.fout) { $parts += ('afade=t=out:st={0}:d={1}:curve=qsin' -f (F $c.fout[0]), (F ([math]::Max(0.005, [double]$c.fout[1])))) }
        $ms = [math]::Max(0, [math]::Round([double]$c.at * 1000))
        if ($ms -gt 0) { $parts += "adelay=delays=$($ms):all=1" }
        $b = @(); if ($c.bass) { $b = @($c.bass | Where-Object { $null -ne $_ }) }
        if ($b.Count) {
            $en = (@($b | ForEach-Object { 'between(t,{0},{1})' -f (F $_[0]), (F $_[1]) })) -join '+'
            $parts += ("bass@b{0}=g=-30:f=160:enable='{1}'" -f $n, $en)
        }
        [void]$lines.Add($f + ($parts -join ',') + "[c$n];")
        $labels += "[c$n]"
        $n++
    }
    $dur = [double]$plan.duration
    [void]$lines.Add(('{0}amix=inputs={1}:normalize=0:dropout_transition=0,atrim=end={2},alimiter=limit=0.95:level=false,afade=t=out:st={3}:d=1.5[out]' -f $labels, $n, (F $dur), (F ([math]::Max(0, $dur - 1.5)))))
    $graph = Join-Path $dir 'graphe.txt'
    [IO.File]::WriteAllText($graph, ($lines -join "`n"), (New-Object Text.UTF8Encoding $false))
    $meta = Join-Path $dir 'meta.txt'
    $mt = ";FFMETADATA1`ntitle=$($plan.title -replace '[=;#\\\n]', ' ')`nartist=Mixtape YT MP3`n"
    foreach ($ch in @($plan.chapters | Where-Object { $null -ne $_ })) { $mt += "[CHAPTER]`nTIMEBASE=1/1000`nSTART=$([math]::Round([double]$ch.s * 1000))`nEND=$([math]::Round([double]$ch.e * 1000))`ntitle=$(([string]$ch.title) -replace '[=;#\\\n]', ' ')`n" }
    [IO.File]::WriteAllText($meta, $mt, (New-Object Text.UTF8Encoding $false))
    if ($preview) { $out = Join-Path $dir 'apercu.mp3' }
    else {
        $od = Join-Path (Get-Out) 'Mixtapes'
        if (-not (Test-Path -LiteralPath $od)) { [void](New-Item -ItemType Directory -Path $od) }
        $base = Get-SafeName ([string]$plan.title); if (-not $base) { $base = 'Mixtape' }
        $out = Join-Path $od ($base + '.mp3'); $k = 2
        while (Test-Path -LiteralPath $out) { $out = Join-Path $od ("$base ($k).mp3"); $k++ }
    }
    $a = @('-v', 'error', '-y')
    foreach ($i in $inputs) { $a += @('-i', $i) }
    $a += @('-i', $meta)
    $a += $(if ((Get-FfMajor) -lt 7) { @('-filter_complex_script', $graph) } else { @('-/filter_complex', $graph) })
    $a += @('-map', '[out]', '-map_metadata', [string]$inputs.Count, '-c:a', 'libmp3lame', '-b:a', $(if ($preview) { '192k' } else { '320k' }), '-id3v2_version', '3',
        '-progress', (Join-Path $dir 'progression.txt'), '-nostats', $out)
    Remove-Item -LiteralPath (Join-Path $dir 'progression.txt') -Force -ErrorAction SilentlyContinue
    $script:mxRun = @{ proc = (Start-Proc $Ffmpeg $a (Join-Path $dir 'ffmpeg.log')); out = $out; preview = $preview; dur = $dur; plan = $plan; t0 = Get-Date }
    $script:mx = @{ status = 'rendu'; preview = $preview; progress = 0; error = ''; out = ''; n = [int]$script:mx.n }
    return ''
}
function Update-Mx {
    $r = $script:mxRun; if (-not $r) { return }
    $dir = Join-Path $Data 'mixtape'
    $pt = Read-Shared (Join-Path $dir 'progression.txt') | Where-Object { $_ -like 'out_time=*' } | Select-Object -Last 1
    if ($pt -and $pt -match 'out_time=(\d+):(\d+):([\d.]+)') {
        $sec = [int]$Matches[1] * 3600 + [int]$Matches[2] * 60 + [double]::Parse($Matches[3], $Inv)
        if ($r.dur -gt 0) { $script:mx.progress = [math]::Min(99, [math]::Round($sec * 100 / $r.dur)) }
    }
    if (-not $r.proc.HasExited) { return }
    $script:mxRun = $null
    if ($r.proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $r.out)) {
        $err = (Read-Shared (Join-Path $dir 'ffmpeg.log.err')) | Where-Object { $_ } | Select-Object -Last 1
        $script:mx.status = 'erreur'; $script:mx.error = $(if ($err) { "Le rendu a échoué : $err" } else { 'Le rendu a échoué' })
        return
    }
    $script:mx.progress = 100; $script:mx.status = 'fini'; $script:mx.n = [int]$script:mx.n + 1
    $script:mx.secs = [int]((Get-Date) - $r.t0).TotalSeconds
    if ($r.preview) { return }
    # Mixtape finale : liste des morceaux à côté du MP3 et ajout à la bibliothèque
    $plan = $r.plan
    $txt = @("$($plan.title)", '') + @(@($plan.chapters | Where-Object { $null -ne $_ }) | ForEach-Object { '{0}  {1}' -f ([TimeSpan]::FromSeconds([math]::Floor([double]$_.s)).ToString($(if ($r.dur -ge 3600) { 'h\:mm\:ss' } else { 'mm\:ss' }))), $_.title })
    [IO.File]::WriteAllLines(([IO.Path]::ChangeExtension($r.out, $null).TrimEnd('.') + ' - liste des morceaux.txt'), [string[]]$txt, (New-Object Text.UTF8Encoding $true))
    $fi = Get-Item -LiteralPath $r.out
    $sec = $r.dur
    $d = $(if ($sec -ge 3600) { '{0}:{1:00}:{2:00}' -f [math]::Floor($sec / 3600), [math]::Floor(($sec % 3600) / 60), [math]::Floor($sec % 60) } else { '{0}:{1:00}' -f [math]::Floor($sec / 60), [math]::Floor($sec % 60) })
    $id = [guid]::NewGuid().ToString('N').Substring(0, 10)
    [void]$history.Insert(0, [PSCustomObject]@{
        id = $id; vid = ''; title = [string]$plan.title; uploader = 'Mixtape YT MP3'; duration = $d; file = $fi.Name; path = $fi.FullName
        size = $fi.Length; quality = 320; srcAbr = 0; srcCodec = ''; thumb = ''; normalized = $true; trimmed = $false; cleaned = $false
        date = (Get-Date).ToString('dd/MM/yyyy HH:mm')
    })
    Save-History
    $script:mx.out = $fi.FullName; $script:mx.id = $id
    Add-News "Mixtape « $($plan.title) » créée ($d)"
}

function Stop-Current {
    if ($script:proc -and -not $script:proc.HasExited) {
        try { & taskkill.exe /PID $script:proc.Id /T /F | Out-Null } catch { try { $script:proc.Kill() } catch {} }
    }
}

# =====================================================================
#  Serveur HTTP local
# =====================================================================
$Latin1 = [Text.Encoding]::GetEncoding(28591)

# Lit une requête HTTP/1.1 complète (en-têtes + corps) depuis la connexion
function Read-HttpRequest($client) {
    $client.ReceiveTimeout = 5000
    $client.SendTimeout = 5000   # un lecteur qui ne lit plus ne doit jamais bloquer le serveur
    $ns = $client.GetStream()
    $ms = New-Object IO.MemoryStream
    $buf = New-Object byte[] 16384
    $headEnd = -1
    while ($headEnd -lt 0) {
        $n = $ns.Read($buf, 0, $buf.Length)
        if ($n -le 0) { return $null }
        $ms.Write($buf, 0, $n)
        $headEnd = $Latin1.GetString($ms.ToArray()).IndexOf("`r`n`r`n")
        if ($ms.Length -gt 1MB) { return $null }
    }
    $all = $ms.ToArray()
    $lines = $Latin1.GetString($all, 0, $headEnd) -split "`r`n"
    $first = $lines[0] -split ' '
    if ($first.Count -lt 2) { return $null }
    $headers = @{}
    foreach ($l in ($lines | Select-Object -Skip 1)) {
        $i = $l.IndexOf(':')
        if ($i -gt 0) { $headers[$l.Substring(0, $i).Trim().ToLower()] = $l.Substring($i + 1).Trim() }
    }
    $len = 0
    if ($headers['content-length']) { $len = [int64]$headers['content-length'] }
    if ($len -gt 600MB) { return $null }
    $bodyStart = $headEnd + 4
    $bytes = New-Object byte[] $len
    $have = [math]::Min($len, $all.Length - $bodyStart)
    if ($have -gt 0) { [Array]::Copy($all, $bodyStart, $bytes, 0, $have) }
    if ($len -gt 1MB) { $client.ReceiveTimeout = 30000 }
    while ($have -lt $len) {
        $n = $ns.Read($bytes, $have, [int][math]::Min(1MB, $len - $have))
        if ($n -le 0) { break }
        $have += $n
    }
    $body = ''
    if ($len -gt 0 -and $len -le 1MB) { $body = [Text.Encoding]::UTF8.GetString($bytes, 0, $have) }
    $parts = $first[1] -split '\?', 2
    return @{
        Method = $first[0].ToUpper()
        Path   = $parts[0]
        Query  = $(if ($parts.Count -gt 1) { $parts[1] } else { '' })
        Origin = $headers['origin']
        Range  = $headers['range']
        Body   = $body
        Bytes  = $bytes
        Length = $have
        Stream = $ns
    }
}

function Send($ctx, [int]$code, [string]$body, [string]$type) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    $reason = @{ 200 = 'OK'; 403 = 'Forbidden'; 404 = 'Not Found'; 500 = 'Internal Server Error' }[$code]
    $head = "HTTP/1.1 $code $reason`r`nContent-Type: $type`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $hb = $Latin1.GetBytes($head)
    $ctx.Stream.Write($hb, 0, $hb.Length)
    $ctx.Stream.Write($bytes, 0, $bytes.Length)
    $ctx.Stream.Flush()
}
# Diffuse un fichier audio par morceaux (requêtes « Range ») : permet au lecteur d'avancer/reculer,
# et chaque réponse est plafonnée à 2 Mo pour que le serveur reste réactif pendant la lecture
# Logo de YT MP3 (lecture + téléchargement + étincelle IA) : icône de la fenêtre et de la barre des tâches
$IconPng = @{
    '/icon.png' = [Convert]::FromBase64String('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')
    '/favicon.ico' = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAABmJLR0QA/wD/AP+gvaeTAAAFe0lEQVRYhc2XXYic5RXHf+c8b3Zndnbjbkx1k6y1UUNjtoG2gqJelApe1KKlSOlVIBBQc6EF602xl+2lUNRKaiNSainU0tIUEfwoIrS0vYogQpOSTc2GrImZZD+Szcy8zzm9eN6Pmcxsa1vUPvAyM8++M7//cz7+5134lJeM2uwefO42Y+wRD9lXXLI5JzQdxV1xFDPBTXETzBSP6dWi4FExA4uKm17yXE/GXN9wyQ7f8srd7/5LAb7/xUa30T1E2LTPNFPXgBNwCZQCzBO4gpskWEx7sRDhUYhR8VyxqBghuoRDebP1+PzL890hAb7/xUav0XvTQnaXa4aHLIE1w1EgYEgBL05bwk2wKEUE0p5FxXIBCeQdwT1gKIj+wZrjXytFaBX2sSuHTMNdCRpquGYQMizUn03TPeVrFSEJ9UUAyZjZtxMnwZ2AeXaPX+apkqsA3Yee/bLrpn11uPvhAQ8BQvFeAxRQSPeaaPXZJOCe9sO2FtMPzJLNtdJvErB0HTx6//H5SoBZ9rChWsGLEyGKi6Z0hPp0Rt9JRarvGIp7QLc02fzADma/twsE5r5/M1senEW3jOMEokiIxgGADMA8+yqEqsrrnGtxSiXbcz2Ne3aCCutvn+bynz7AIjgCSAGX1CVoUV51jaf7AlEiEaWncm8lQNDtVlQ4Xrab4K7ggrQatL49D5p+cPLBXTTu2M7yrxfoHFtNcJNCvBDbkfaRc6z8eY2dT3+e939wivVTkShCRMlFMNEb6xR4aFnf6QdaLQrMTFTwcmVzLa79zheY3r8L3dyoTl5WuxHonMk5f6TN+uIgPIoSkak6BaXJmBY5FRDFijC6DcJ7C6s4MLZzionbt9L84haWXz3Lhd+fxXJSKlwxDyz9/HyC+wCcKFp3QXK1IodW97VHwfJhAe3Dx2g///fazcaU6W/MMvfD3bRun0lR8FRTec5IeCzqIwlwwYxBezVJlhsFrhJgHYidIQdn0/VjbHvsBuaevJGxHU1yhOgyEj4QAbMiZEP2WjhaHASVs2Cj1drb4uanPsu2A9dhE2EkPJf+CBQpqAZLYa9pyJDe505c6aWWismKAeJKjuc+JEKCcN3Xr2HvMzcwPjc2BB9IgfXnvBIhqaCKGrj4q5Oc/u5RLv21TSwis/aXiyw8doyzL32wYTTGt2Zs/+Y1Q/CrUlBHoB4ypZi017h1Gjfl3E/+gXUF68HSc6cxUyb2Tm4ogMKErobHgRREJRYn96jFSE1XLPyg+aUZtj50U/r7ZSe/nGb+7MEdTN22sYArH0YWfrc2BI/FHMyqCCDJ95XkCeUc8BQFgNYdM2w14cwzp3BXtj26g813To0+dXQWX13j+C9XubLOELwswqwqQldMCvtNVlk7Y6zbcOrOabKZMRxhYndzJPzCO1f42+GLrCzGkSfPhyIQBRMBLdpRtM8NdciImrsnRoLXz/Q48dIyS39cH5nzfnjsj4CVA6iAQwp/KcRs5KNjtazjLP52mZO/WaXX5SPByy5IKSgfFjykdNAHl9RyoxMN595e48TPLrDe9pGtthG89IFSwKoRpsonGSNUU81d6Sz28OhIqCNx6USHhZ+2ufBeZ6TJ/Dt4LrJSCYgeTkHYU8H7nuGcQLdtLP5oic9861pQOHNkmaXX18ht2F4/Ipwo+n4lAA+vu4Q9o+Dl3vm3Vjn71qUNB8t/CCeKvEZlRJIdNkLcCD7iYeJ/gyMxanihEnDLK3e/6xIOfUJwTPXHT/xi/D36/y/Im63HnezNjxseRd+YnBx/ouRWAuZfnu/6xKb7nPCsE+LHEXZTfXpqavy+h5+XXskd6TBH7z8+H40DXZV7TfRzEZn8L+FrUfRkFHktanihDPv/1fon+WcX0g26wvgAAAAASUVORK5CYII=')
    '/apple-touch-icon.png' = [Convert]::FromBase64String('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')
}
function Send-Bytes($ctx, [byte[]]$bytes, [string]$type) {
    $head = "HTTP/1.1 200 OK`r`nContent-Type: $type`r`nContent-Length: $($bytes.Length)`r`nCache-Control: max-age=86400`r`nConnection: close`r`n`r`n"
    $hb = $Latin1.GetBytes($head)
    $ctx.Stream.Write($hb, 0, $hb.Length); $ctx.Stream.Write($bytes, 0, $bytes.Length); $ctx.Stream.Flush()
}
function Send-File($ctx, [string]$path, [string]$type) {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $total = $fs.Length
        $start = [int64]0; $end = $total - 1
        if ($ctx.Range -match 'bytes=(\d*)-(\d*)') {
            if ($Matches[1]) {
                $start = [int64]$Matches[1]
                if ($Matches[2]) { $end = [math]::Min([int64]$Matches[2], $total - 1) }
            } elseif ($Matches[2]) {
                $start = [math]::Max([int64]0, $total - [int64]$Matches[2])   # « bytes=-500 » : les 500 derniers octets
            }
        }
        if ($total -eq 0 -or $start -ge $total) {
            $hb = $Latin1.GetBytes("HTTP/1.1 416 Range Not Satisfiable`r`nContent-Range: bytes */$total`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
            $ctx.Stream.Write($hb, 0, $hb.Length); return
        }
        $max = 2MB
        if (($end - $start + 1) -gt $max) { $end = $start + $max - 1 }
        $len = $end - $start + 1
        $head = "HTTP/1.1 206 Partial Content`r`nContent-Type: $type`r`nAccept-Ranges: bytes`r`n" +
                "Content-Range: bytes $start-$end/$total`r`nContent-Length: $len`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
        $hb = $Latin1.GetBytes($head)
        $ctx.Stream.Write($hb, 0, $hb.Length)
        [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
        $buf = New-Object byte[] 65536
        $left = $len
        while ($left -gt 0) {
            $n = $fs.Read($buf, 0, [int][math]::Min($buf.Length, $left))
            if ($n -le 0) { break }
            $ctx.Stream.Write($buf, 0, $n)
            $left -= $n
        }
        $ctx.Stream.Flush()
    } finally { $fs.Close() }
}

function Send-Json($ctx, $obj) { Send $ctx 200 (ConvertTo-Json -InputObject $obj -Depth 5 -Compress) 'application/json; charset=utf-8' }

function Get-State {
    $outPfx = (Get-Out).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $hist = @($history | ForEach-Object {
        [PSCustomObject]@{
            id = $_.id; vid = $_.vid; thumb = $_.thumb; title = $_.title; uploader = $_.uploader; duration = $_.duration
            size = $_.size; quality = $_.quality; date = $_.date; srcAbr = $_.srcAbr; srcCodec = $_.srcCodec; normalized = [bool]$_.normalized; trimmed = [bool]$_.trimmed; cleaned = [bool]$_.cleaned
            exists = (Test-Path -LiteralPath (Get-HistPath $_))
            voix = [bool]($_.voix -and (Test-Path -LiteralPath $_.voix))
            instru = [bool]($_.instru -and (Test-Path -LiteralPath $_.instru))
            sep = $(if ($sq = Find-Sep $_.id) { @{ status = $sq.status; progress = $sq.progress; error = $sq.error } } else { $null })
            chapters = $_.chapters; fromMix = $_.fromMix; part = $_.part; local = [bool]$_.local; file = $_.file
            outside = [bool]($_.local -and -not ([string]$_.path).StartsWith($outPfx, [StringComparison]::OrdinalIgnoreCase))
            splitDir = $(if ($_.splitDir -and (Test-Path -LiteralPath $_.splitDir)) { $_.splitDir } else { '' })
            split = $(if ($sp = Find-Split $_.id) { @{ status = $sp.status; progress = $sp.progress; done = $sp.done; total = $sp.total; error = $sp.error } } else { $null })
        }
    })
    $q = @($queue | ForEach-Object {
        [PSCustomObject]@{
            id = $_.id; url = $_.url; quality = $_.quality; status = $_.status; progress = $_.progress
            title = $_.title; uploader = $_.uploader; duration = $_.duration; vid = $_.vid; thumb = $_.thumb; error = $_.error
            attempt = $_.attempt; tries = $Clients.Count; blocked = $_.blocked
            auto = $_.auto; analysed = $_.analysed; srcAbr = $_.srcAbr; srcCodec = $_.srcCodec
            dz = $(if ($_.dz) { @{ artist = $_.dz.artist; title = $_.dz.title } } else { $null })
        }
    })
    $setup = Get-SetupState
    $mb = 0
    if ($setup -eq 'installation') { $mb = Get-SetupMb }
    return @{
        setup = $setup; setupError = $script:setupError; setupMb = $mb; queue = $q; history = $hist
        settings = @{ outDir = (Get-Out); cookies = $script:settings.cookies; quality = $script:settings.quality; normalize = $script:settings.normalize; trim = $script:settings.trim; clean = $script:settings.clean; sources = @($script:settings.sources); defaultDir = $DefaultOut }
        version = (Get-Version); appVersion = $AppVersion; installed = $Installed
        update = @{
            state = $script:upd.state; latest = $script:upd.latest; error = $script:upd.error; canApply = $CanSelfUpdate
            notes = @($script:upd.notes); busy = (Test-Busy); planned = $script:updateWhenIdle; prev = (Get-PrevVersion)
        }
        fimp = @{ status = $script:fimp.status; n = $script:fimp.n; name = $script:fimp.name; total = $script:fimp.total; ids = @($script:fimp.ids) }
        playlist = @{ status = $script:pl.status; title = $script:pl.title; count = $script:pl.count; single = $script:pl.single; radio = $script:pl.radio; followed = $script:pl.followed; sample = @($script:pl.sample); listId = $script:pl.listId; dz = [bool]$script:pl.dz; error = [string]$script:pl.error; dzType = [string]$script:pl.dzType }
        follows = @($script:follows | ForEach-Object { @{ listId = $_.listId; title = $_.title; count = @($_.seen).Count; last = $_.last; dz = [bool]$_.dz } })
        followBusy = [bool]($script:followRun -or $script:followQueue.Count)
        news = @($script:news)
        export = $script:exp
        mixtape = $script:mx
        remoteOn = [bool]$script:remL
        packImport = $script:imp
        pick = @{ status = $script:pick.status; n = $script:pick.n; kind = $script:pick.kind; dir = $script:pick.dir }
        separation = @{ state = (Get-SepState); step = (Get-SepStep); error = $script:sepInstallError
            gpu = (Get-GpuState); gpuName = (Get-GpuName); gpuError = $script:gpuError }
        search = @{
            status = $script:search.status; q = $script:search.q; count = $script:search.count
            sources = $script:search.sources; results = @($script:search.results)
        }
    }
}

function Invoke-Request($ctx) {
    $path = $ctx.Path
    $origin = $ctx.Origin
    if ($origin -and $origin.TrimEnd('/') -ne $Url.TrimEnd('/')) { Send $ctx 403 '{}' 'application/json'; return }

    if ($ctx.Method -eq 'GET') {
        if ($path -eq '/' -or $path -eq '/index.html') { Send $ctx 200 $Html 'text/html; charset=utf-8'; return }
        if ($IconPng.ContainsKey($path)) { Send-Bytes $ctx $IconPng[$path] 'image/png'; return }
        if ($path -match '^/pochette/([0-9a-f]{12}\.jpg)$') {
            $f = Join-Path (Join-Path $Data 'pochettes') $Matches[1]
            if (Test-Path -LiteralPath $f) { Send-Bytes $ctx ([IO.File]::ReadAllBytes($f)) 'image/jpeg' } else { Send $ctx 404 '' 'text/plain' }
            return
        }
        if ($path -match '^/media/([A-Za-z0-9]+)/(orig|voix|instru)\.mp3$') {
            $h = Find-Hist $Matches[1]
            $f = $null
            if ($h) {
                switch ($Matches[2]) { 'orig' { $f = Get-HistPath $h } 'voix' { $f = $h.voix } 'instru' { $f = $h.instru } }
            }
            if ($f -and (Test-Path -LiteralPath $f)) { Send-File $ctx $f 'audio/mpeg' } else { Send $ctx 404 'Introuvable' 'text/plain; charset=utf-8' }
            return
        }
        if ($path -match '^/mxmedia/(m[0-9a-f]{12})$') {
            $f = $script:mxFiles[$Matches[1]]
            if ($f -and (Test-Path -LiteralPath $f)) { Send-File $ctx $f 'audio/mpeg' } else { Send $ctx 404 'Introuvable' 'text/plain; charset=utf-8' }
            return
        }
        if ($path -match '^/son/(.+)$') {
            $f = Get-SoundPath ([Uri]::UnescapeDataString($Matches[1]))
            if ($f -and (Test-Path -LiteralPath $f)) { Send-File $ctx $f 'audio/wav' } else { Send $ctx 404 'Introuvable' 'text/plain; charset=utf-8' }
            return
        }
        if ($path -eq '/mxapercu.mp3') {
            $f = Join-Path $Data 'mixtape\apercu.mp3'
            if (Test-Path -LiteralPath $f) { Send-File $ctx $f 'audio/mpeg' } else { Send $ctx 404 'Introuvable' 'text/plain; charset=utf-8' }
            return
        }
        if ($path -eq '/api/state') {
            $script:lastSeen = Get-Date
            $script:byeAt = $null
            Send-Json $ctx (Get-State); return
        }
        Send $ctx 404 'Introuvable' 'text/plain; charset=utf-8'; return
    }

    # La fenêtre principale publie l'état pour le téléphone et récupère ses commandes (toutes les 200 ms)
    if ($path -eq '/api/remote') {
        $raw = [string]$ctx.Body
        $mm = [regex]::Match($raw, '^\{"status":(.*),"lib":(.*)\}$', 'Singleline')
        if ($mm.Success) {
            if ($mm.Groups[1].Value -ne 'null') { $script:remStatus = $mm.Groups[1].Value }
            if ($mm.Groups[2].Value -ne 'null') { $script:remLib = $mm.Groups[2].Value }
        }
        $cmds = ($script:remQ.ToArray()) -join ','; $script:remQ.Clear()
        $ph = $(if (((Get-Date) - $script:remPhone).TotalSeconds -lt 5) { 'true' } else { 'false' })
        Send-Raw $ctx ('{"cmds":[' + $cmds + '],"phone":' + $ph + '}'); return
    }
    $body = $null
    try {
        $raw = $ctx.Body
        if ($raw -and $raw.Trim().StartsWith('{')) { $body = $raw | ConvertFrom-Json }
    } catch {}
    $id = $null
    if ($body -and $body.id) { $id = [string]$body.id }

    switch ($path) {
        '/api/add' {
            Add-Urls @($body.urls)
        }
        '/api/cancel' {
            $it = Find-Queue $id
            if ($it) {
                if ($it -eq $script:current) { $it.status = 'annule'; Stop-Current }
                $queue.Remove($it)
            }
        }
        '/api/dismiss' { $it = Find-Queue $id; if ($it) { $queue.Remove($it) } }
        '/api/importdir' { $err = Start-FolderImport ([string]$body.dir); if ($err) { Send-Json $ctx @{ error = $err }; return } }
        '/api/libscan' { if (-not $script:lib.job -and ((Get-Date) - $script:lib.last).TotalSeconds -ge 5) { $script:lib.want = $true } }
        '/api/dzpick' {
            # Version choisie à la main pour un titre Deezer : on garde ses infos Deezer
            $it = Find-Queue ([string]$body.id); $u = [string]$body.url
            if ($it -and $it.dz -and $it.status -eq 'erreur' -and $u -match '^https?://') {
                $it.url = $u; $it.vid = $(if ($u -match '[?&]v=([\w-]{11})') { $Matches[1] } else { '' }); $it.match = 'choix manuel'
                $it.status = 'attente'; $it.error = ''; $it.progress = 0; $it.attempt = 0; $it.blocked = $false; $it.analysed = $false
                Start-Next
            }
        }
        '/api/retry'   {
            $it = Find-Queue $id
            if ($it) {
                $it.status = 'attente'; $it.error = ''; $it.progress = 0; $it.attempt = 0; $it.blocked = $false; $it.analysed = $false; $it.cleanTitle = ''; $it.cleanArtist = ''; $it.title = ''
                if ($it.dz) { $it.url = ''; $it.resolveStep = 0; $it.vid = ''; $it.title = $it.dz.title; $it.uploader = $it.dz.artist }
                Start-Next
            }
        }
        '/api/play'    {
            $h = Find-Hist $id
            if ($h) { $p = Get-HistPath $h; if (Test-Path -LiteralPath $p) { Invoke-Item -LiteralPath $p } }
        }
        '/api/reveal'  {
            $h = Find-Hist $id
            if ($h) { $p = Get-HistPath $h; if (Test-Path -LiteralPath $p) { Open-Explorer '' $p } }
        }
        '/api/delete'  {
            $h = Find-Hist $id
            if ($h) {
                $p = Get-HistPath $h
                Add-Type -AssemblyName Microsoft.VisualBasic
                foreach ($f in @($p, $h.voix, $h.instru)) {
                    if ($f -and (Test-Path -LiteralPath $f)) {
                        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($f, 'OnlyErrorDialogs', 'SendToRecycleBin')
                    }
                }
                $history.Remove($h); Save-History
            }
        }
        '/api/forget'  { $h = Find-Hist $id; if ($h) { $history.Remove($h); Save-History } }
        '/api/recording' {
            $err = Save-Recording $ctx
            if ($err) { Send-Json $ctx @{ error = $err }; return }
            Send-Json $ctx @{ ok = $true }; return
        }
        '/api/checkupdate' { Start-UpdateCheck -Manual }
        '/api/cancelupdate' { $script:updateWhenIdle = $false }
        '/api/update' {
            if ($body -and $body.whenIdle -and (Test-Busy)) {
                $script:updateWhenIdle = $true
                Send-Json $ctx @{ ok = $true; planned = $true }; return
            }
            $err = Invoke-SelfUpdate
            if ($err) { Send-Json $ctx @{ error = $err }; return }
            Send-Json $ctx @{ ok = $true; restarting = $true }; return
        }
        '/api/rollback' {
            $err = Invoke-Rollback
            if ($err) { Send-Json $ctx @{ error = $err }; return }
            Send-Json $ctx @{ ok = $true; restarting = $true }; return
        }
        '/api/gpuinstall' { if ((Get-GpuState) -in @('dispo', 'erreur') -and (Get-SepState) -eq 'pret' -and -not $script:sepProc) { Start-GpuInstall } }
        '/api/sepinstall' { if ((Get-SepState) -ne 'installation') { Start-SepInstall } }
        '/api/separate' {
            if ((Find-Hist $id) -and -not (Find-Sep $id)) {
                [void]$sepQueue.Add([PSCustomObject]@{ id = $id; status = 'attente'; progress = 0; error = ''; phase = ''; tmp = ''; started = $null; gpu = $false; cpuOnly = $false })
                Start-NextSep
            }
        }
        '/api/sepcancel' {
            $sq = Find-Sep $id
            if ($sq) {
                if ($sq -eq $script:sepCur -and $script:sepProc -and -not $script:sepProc.HasExited) {
                    $sq.status = 'annule'
                    try { & taskkill.exe /PID $script:sepProc.Id /T /F | Out-Null } catch { try { $script:sepProc.Kill() } catch {} }
                }
                $sepQueue.Remove($sq)
            }
        }
        '/api/playstem' {
            $h = Find-Hist $id
            $stem = [string]$body.stem
            if ($h -and ($stem -eq 'voix' -or $stem -eq 'instru') -and $h.$stem -and (Test-Path -LiteralPath $h.$stem)) { Invoke-Item -LiteralPath $h.$stem }
        }
        '/api/search'  {
            $n = 8
            if ($body.more -and $script:search.q -eq ([string]$body.q).Trim()) { $n = [math]::Min(40, [int]$script:search.count + 8) }
            Start-Search ([string]$body.q) $n
        }
        '/api/folder'  { Open-Explorer (Get-Out) '' }
        '/api/settings' {
            if ($body.cookies -eq 'firefox' -or $body.cookies -eq 'aucun') { $script:settings.cookies = [string]$body.cookies }
            if (@('auto', '192', '320') -contains [string]$body.quality) { $script:settings.quality = [string]$body.quality }
            if ($null -ne $body.normalize) { $script:settings.normalize = [bool]$body.normalize }
            if ($null -ne $body.trim) { $script:settings.trim = [bool]$body.trim }
            if ($null -ne $body.clean) { $script:settings.clean = [bool]$body.clean }
            if ($null -ne $body.sources) { $script:settings.sources = @(@($body.sources) | Where-Object { $SourceNames.Contains([string]$_) }) }
            if ($body.outDir) {
                $d = ([string]$body.outDir).Trim().Trim('"')
                if (-not [IO.Path]::IsPathRooted($d)) {
                    Send-Json $ctx @{ error = 'Indique un chemin complet, par exemple D:\Musique' }; return
                }
                try { if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) } }
                catch { Send-Json $ctx @{ error = "Impossible de créer ce dossier : $($_.Exception.Message)" }; return }
                $script:settings.outDir = $d
            }
            if ($body.reset) { $script:settings.outDir = $DefaultOut }
            Save-Settings
        }
        '/api/pickfolder' { Start-Pick 'out' 'Choisis le dossier où enregistrer les MP3' (Get-Out) }
        '/api/plinfo' { Start-PlInfo ([string]$body.url) }
        '/api/plclose' {
            if ($script:plProc) {
                if ($script:plProc.dz) { Stop-Job $script:plProc.job -ErrorAction SilentlyContinue; Remove-Job $script:plProc.job -Force -ErrorAction SilentlyContinue }
                else { try { $script:plProc.proc.Kill() } catch {} }
                $script:plProc = $null
            }
            $script:pl = @{ status = 'vide' }
        }
        '/api/addplaylist' {
            if ($script:pl.status -eq 'ok' -and $script:pl.dz) {
                $tr = @($script:pl.tracks); $n = 0
                if ($body.all) { $n = Add-DeezerTracks $tr }
                if ($body.follow -and -not $script:pl.followed) {
                    [void]$script:follows.Add([PSCustomObject]@{ listId = $script:pl.listId; url = $script:pl.dzUrl; title = $script:pl.title; seen = @($tr | ForEach-Object { [string]$_.id }); last = (Get-Date).ToString('dd/MM HH:mm'); dz = $true })
                    Save-Follows
                }
                $script:pl = @{ status = 'vide' }
                Send-Json $ctx @{ ok = $true; added = $n }; return
            }
            if ($script:pl.status -eq 'ok') {
                $ids = @($script:pl.ids)
                if ($body.all) { Add-Urls @($ids | ForEach-Object { "https://www.youtube.com/watch?v=$_" }) }
                elseif ($script:pl.single) { Add-Urls @($script:pl.url) }
                if ($body.follow -and $script:pl.listId -and -not $script:pl.radio -and -not $script:pl.followed) {
                    [void]$script:follows.Add([PSCustomObject]@{ listId = $script:pl.listId; url = "https://www.youtube.com/playlist?list=$($script:pl.listId)"; title = $script:pl.title; seen = $ids; last = (Get-Date).ToString('dd/MM HH:mm') })
                    Save-Follows
                }
                $script:pl = @{ status = 'vide' }
            }
        }
        '/api/unfollow' { foreach ($f in @($script:follows | Where-Object { $_.listId -eq [string]$body.listId })) { $script:follows.Remove($f) }; Save-Follows }
        '/api/followcheck' { Start-FollowCheck }
        '/api/split' {
            $h = Find-Hist $id
            if ($h -and -not (Find-Split $id)) { [void]$splitQueue.Add(@{ id = $id; status = 'attente'; progress = 0; done = 0; total = 0; error = '' }); Start-NextSplit }
        }
        '/api/splitcancel' {
            $sp = Find-Split $id
            if ($sp) {
                if ($sp -eq $script:splitCur) { try { if (-not $sp.proc.HasExited) { $sp.proc.Kill() } } catch {}; Start-Sleep -Milliseconds 300; Remove-Item -LiteralPath $sp.tmp -Recurse -Force -ErrorAction SilentlyContinue; $script:splitCur = $null }
                $splitQueue.Remove($sp)
            }
        }
        '/api/pickdir' {
            $k = [string]$body.kind
            Start-Pick $k $(if ($k -eq 'autodj') { 'Choisis le dossier de morceaux à enchaîner avec l''Auto-DJ (les sous-dossiers sont inclus)' } elseif ($k -eq 'mx') { 'Choisis le dossier de MP3 à mixer (les sous-dossiers sont inclus)' } elseif ($k -eq 'pack') { 'Choisis le pack de sons (fichier ZIP) ou des sons à importer' } elseif ($k -eq 'packdir') { 'Choisis le dossier de sons à importer (les sous-dossiers sont inclus)' } else { 'Choisis la clé USB ou le dossier où copier les titres' }) ''
        }
        '/api/export' {
            if ($script:expJob) { Send-Json $ctx @{ error = 'Une copie est déjà en cours' }; return }
            $err = Start-Export @($body.ids) ([string]$body.dest) ([bool]$body.numbered) ([bool]$body.ascii)
            if ($err) { Send-Json $ctx @{ error = $err }; return }
        }
        '/api/exportdone' { if (-not $script:expJob) { $script:exp = @{ status = 'vide' } } }
        '/api/remoteset' {
            $script:settings.remote = [bool]$body.on; Save-Settings
            if ($script:settings.remote) { Start-Remote } else { Stop-Remote }
            Send-Json $ctx @{ remote = (Get-RemoteInfo) }; return
        }
        '/api/remoteinfo' {
            if ($body.fw -and $script:remL -and -not $script:fw.job -and $script:fw.st -ne 'na' -and ((Get-Date) - $script:fw.t).TotalSeconds -gt 20) { Start-FwCheck }
            Send-Json $ctx @{ remote = (Get-RemoteInfo) }; return
        }
        '/api/remotefw' { $e = Open-Firewall; Send-Json $ctx @{ error = $e; remote = (Get-RemoteInfo) }; return }
        '/api/remotenewkey' {
            $script:settings.remoteKey = ''; Stop-Remote; Start-Remote
            Send-Json $ctx @{ remote = (Get-RemoteInfo) }; return
        }
        '/api/mxscan' {
            $res = New-Object System.Collections.ArrayList
            if ($body.dir) {
                $d = [string]$body.dir
                if (-not (Test-Path -LiteralPath $d)) { Send-Json $ctx @{ error = 'Dossier introuvable' }; return }
                # Parcours borné (400 fichiers, 6 s) : choisir « C:\ » ou un énorme dossier ne doit pas figer le moteur
                $found = New-Object System.Collections.ArrayList
                $todo = New-Object System.Collections.Queue; $todo.Enqueue($d)
                $sw = [Diagnostics.Stopwatch]::StartNew()
                while ($todo.Count -and $found.Count -lt 400 -and $sw.ElapsedMilliseconds -lt 6000) {
                    $cur = $todo.Dequeue()
                    try { foreach ($f in [IO.Directory]::EnumerateFiles($cur)) { if ($AudioExt -contains [IO.Path]::GetExtension($f).ToLower()) { [void]$found.Add($f); if ($found.Count -ge 400) { break } } } } catch {}
                    if ($body.recursive) { try { foreach ($sd in [IO.Directory]::EnumerateDirectories($cur)) { $todo.Enqueue($sd) } } catch {} }
                }
                $files = @($found | Sort-Object | ForEach-Object { New-Object IO.FileInfo $_ })
                foreach ($fi in $files) { [void]$res.Add((Register-MxFile $fi)) }
            }
            foreach ($pth in @($body.paths)) { if ($pth -and (Test-Path -LiteralPath ([string]$pth))) { [void]$res.Add((Register-MxFile (Get-Item -LiteralPath ([string]$pth)))) } }
            Send-Json $ctx @{ files = @($res) }; return
        }
        '/api/mxsounds' { $l = @(Get-SoundList); Send-Json $ctx @{ sounds = $l; userDir = (Get-UserSoundsDir); voices = $(if ($script:sndJob) { 'preparation' } else { $script:voiceState }) }; return }
        '/api/voixrec' {
            if ($ctx.Length -lt 800) { Send-Json $ctx @{ error = 'Enregistrement vide' }; return }
            $script:voixRaw = Join-Path $Data 'voix-brute.webm'
            $fs = [IO.File]::Create($script:voixRaw); try { $fs.Write($ctx.Bytes, 0, [int]$ctx.Length) } finally { $fs.Close() }
            $pm = [regex]::Match([string]$ctx.Query, 'preset=([a-z]+)')
            $err = Invoke-VoiceFx $(if ($pm.Success) { $pm.Groups[1].Value } else { 'sound' })
            Send-Json $ctx @{ ok = -not $err; error = $err }; return
        }
        '/api/packimport' {
            $err = Start-PackImport @(([string]$body.paths) -split '\|')
            if ($err) { Send-Json $ctx @{ error = $err }; return }
        }
        '/api/packdone' { if (-not $script:impJob) { $script:imp = @{ status = 'vide'; done = 0; total = 0; pack = ''; error = '' } } }
        '/api/ttsvoices' { Send-Json $ctx @{ voices = @(Get-TtsVoices) }; return }
        '/api/tts' { $err = Start-Tts ([string]$body.text) ([string]$body.voice) ([int]$body.rate); Send-Json $ctx @{ ok = -not $err; error = $err }; return }
        '/api/ttsstate' { Update-Tts ([string]$body.preset); Send-Json $ctx $script:tts; return }
        '/api/voixfx' { $err = Invoke-VoiceFx ([string]$body.preset); Send-Json $ctx @{ ok = -not $err; error = $err }; return }
        '/api/voixkeep' {
            $src = Join-Path $Data 'voix-apercu.wav'
            if (-not (Test-Path -LiteralPath $src)) { Send-Json $ctx @{ error = 'Aucun enregistrement' }; return }
            $ud = Get-UserSoundsDir; if (-not (Test-Path -LiteralPath $ud)) { [void](New-Item -ItemType Directory -Path $ud -Force) }
            $name = Get-SafeName ([string]$body.name); if (-not $name) { $name = 'Ma voix' }
            $dst = Join-Path $ud ($name + '.wav'); $k = 2
            while (Test-Path -LiteralPath $dst) { $dst = Join-Path $ud ("$name ($k).wav"); $k++ }
            Copy-Item -LiteralPath $src -Destination $dst
            Send-Json $ctx @{ ok = $true; id = ('u:' + [IO.Path]::GetFileName($dst)); sounds = @(Get-SoundList) }; return
        }
        '/api/mxuserdir' {
            $ud = Get-UserSoundsDir
            if (-not (Test-Path -LiteralPath $ud)) { [void](New-Item -ItemType Directory -Path $ud -Force) }
            Open-Explorer $ud ''
        }
        '/api/mxrender' {
            $err = Start-MxRender $body.plan ([bool]$body.preview)
            if ($err) { Send-Json $ctx @{ error = $err }; return }
        }
        '/api/mxcancel' { if ($script:mxRun) { try { $script:mxRun.proc.Kill() } catch {}; $script:mxRun = $null }; $script:mx = @{ status = 'vide'; n = [int]$script:mx.n } }
        '/api/mxreveal' { if ($script:mx.out -and (Test-Path -LiteralPath $script:mx.out)) { Open-Explorer '' $script:mx.out } }
        '/api/setup'   { if (-not ($script:setupJob -and $script:setupJob.State -eq 'Running')) { Start-Setup } }
        '/api/bye'     { $script:byeAt = Get-Date; Send $ctx 200 '{}' 'application/json'; return }
        default        { Send $ctx 404 '{}' 'application/json'; return }
    }
    Send-Json $ctx (Get-State)
}

# =====================================================================
#  Boucle principale
# =====================================================================
$script:lastSeen = Get-Date
$script:byeAt = $null
$script:stopWhy = 'inconnu'
Write-Log ("Démarrage v$AppVersion (port $Port, processus $PID" + $(if ($script:replaced) { ', ancien moteur bloqué remplacé' } else { '' }) + $(if ($Silent) { ', relance' } else { '' }) + ')')
# Relance discrète sur un autre port que celui attendu : la fenêtre déjà ouverte ne le trouverait pas, on en ouvre une
if ($Silent -and $Port -ne 8765) { $Silent = $false }
Start-Setup
Start-UpdateCheck
if ($script:settings.remote) { Start-Remote }
try { Initialize-Sounds; Start-VoiceGen } catch {}
Open-Window

$tick = [Diagnostics.Stopwatch]::StartNew()
$lastLoop = Get-Date
while ($true) {
    try {
        # Traite toutes les connexions en attente, sinon petite pause
        if ($listener.Pending()) {
            $client = $listener.AcceptTcpClient()
            try {
                $ctx = Read-HttpRequest $client
                if ($ctx) {
                    try { Invoke-Request $ctx }
                    catch { if ($ctx.Path -notmatch '^/(media|mxmedia|son|mxapercu)') { Write-Log ("Erreur sur $($ctx.Path) : " + (Format-Err $_)) }; try { Send $ctx 500 (ConvertTo-Json @{ error = $_.Exception.Message } -Compress) 'application/json' } catch {} }
                }
            } catch {}
            finally { try { $client.Close() } catch {} }
            if ($script:restartAfter) { $script:stopWhy = 'mise à jour'; break }
            continue
        }
        if ($script:remL -and $script:remL.Pending()) {
            $rc = $script:remL.AcceptTcpClient()
            try { $ctx = Read-HttpRequest $rc; if ($ctx) { try { Invoke-Remote $ctx } catch { Write-LogOnce 'télécommande' $_ } } } catch {}
            finally { try { $rc.Close() } catch {} }
            continue
        }
        Start-Sleep -Milliseconds 60

        # Sortie de veille : l'horloge a sauté. On laisse à la fenêtre le temps de se manifester
        # au lieu de croire qu'elle a été fermée (cause de l'erreur « Failed to fetch » au réveil).
        $now = Get-Date
        if (($now - $lastLoop).TotalSeconds -gt 20) { $script:lastSeen = $now; $script:byeAt = $null }
        $lastLoop = $now

        if ($tick.ElapsedMilliseconds -lt 400) { continue }
        $tick.Restart()
        try { Update-Job } catch { Write-LogOnce 'Update-Job' $_ }
        try { Update-Search } catch { Write-LogOnce 'Update-Search' $_ }
        try { Update-Sep } catch { Write-LogOnce 'Update-Sep' $_ }
        try { Update-UpdateCheck } catch { Write-LogOnce 'Update-UpdateCheck' $_ }
        try { Update-Recordings } catch { Write-LogOnce 'Update-Recordings' $_ }
        try { Update-PlInfo } catch { Write-LogOnce 'Update-PlInfo' $_ }
        try { Update-Follows } catch { Write-LogOnce 'Update-Follows' $_ }
        try { Update-Split } catch { Write-LogOnce 'Update-Split' $_ }
        try { Update-Export } catch { Write-LogOnce 'Update-Export' $_ }
        try { Update-Mx } catch { Write-LogOnce 'Update-Mx' $_ }
        try { Update-Pick } catch { Write-LogOnce 'Update-Pick' $_ }
        try { Update-VoiceGen } catch { Write-LogOnce 'Update-VoiceGen' $_ }
        try { Update-SoundGen } catch { Write-LogOnce 'Update-SoundGen' $_ }
        try { Update-PackImport } catch { Write-LogOnce 'Update-PackImport' $_ }
        try { Update-LibScan } catch { Write-LogOnce 'Update-LibScan' $_ }
        try { Update-FolderImport } catch { Write-LogOnce 'Update-FolderImport' $_ }
        if ($CanSelfUpdate -and ($now - $script:lastUpdCheck).TotalSeconds -gt $UpdateEvery) { try { Start-UpdateCheck } catch {} }
        # Mise à jour programmée « à la fin des téléchargements » : on l'installe dès que tout est terminé
        if ($script:updateWhenIdle -and -not (Test-Busy)) {
            $script:updateWhenIdle = $false
            $err = Invoke-SelfUpdate
            if ($err) { $script:upd.error = $err } elseif ($script:restartAfter) { $script:stopWhy = 'mise à jour'; break }
        }

        # Fermeture automatique quand la fenêtre est fermée et qu'il n'y a plus rien à faire
        $pending = @($queue | Where-Object { $_.status -eq 'attente' }).Count -gt 0 -and (Get-SetupState) -ne 'erreur'
        if (-not $script:proc -and -not $pending -and -not $script:sepProc -and -not $script:searchProcs.Count -and -not $recQueue.Count -and -not $script:splitCur -and -not $script:expJob -and -not $script:mxRun) {
            if ($script:byeAt -and ($now - $script:byeAt).TotalSeconds -gt 5) { $script:stopWhy = 'fenêtre fermée'; break }
            if (($now - $script:lastSeen).TotalSeconds -gt $IdleSeconds) {
                # Edge endort une fenêtre laissée longtemps en arrière-plan : elle ne donne plus signe de vie mais reste ouverte.
                # On ne s'arrête que si la fenêtre YT MP3 a vraiment disparu.
                if (Test-AppWindow) { $script:lastSeen = $now; Write-Log 'Fenêtre endormie par Edge mais toujours ouverte : le moteur reste prêt' }
                else { $script:stopWhy = 'fenêtre muette depuis 1 h et plus ouverte'; break }
            }
        }
    } catch {
        Write-Log ('Erreur imprévue : ' + (Format-Err $_))
        Start-Sleep -Milliseconds 200   # une erreur imprévue ne doit jamais arrêter le moteur
    }
}
Write-Log "Arrêt : $script:stopWhy"
try { $listener.Stop() } catch {}
Stop-Remote
if ($script:restartAfter) { Restart-Self }   # relance la nouvelle version ; la fenêtre ouverte se reconnecte toute seule
exit
