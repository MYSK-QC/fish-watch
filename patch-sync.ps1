$ErrorActionPreference = 'Stop'
$root = 'D:\fish-tools\fish-watch'
$utf8 = New-Object System.Text.UTF8Encoding($false)

$phone = Join-Path $root 'Sources\Shared\PhoneLink.swift'
$c = [System.IO.File]::ReadAllText($phone, [System.Text.Encoding]::UTF8)
if ($c -notmatch 'requestSync') {
    $insert = @'
    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: (([String: Any]) -> Void)? = nil) {
        #if os(iOS)
        if message["request"] as? String == "sync" {
            flushConversations()
            replyHandler?(["ok": true])
        }
        #endif
    }

    #if os(watchOS)
    func requestSync() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(["request": "sync"], replyHandler: nil)
        }
    }
    #endif

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
'@
    $c = $c.Replace('    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {', $insert)
    [System.IO.File]::WriteAllText($phone, $c, $utf8)
    'PhoneLink patched'
} else { 'PhoneLink already patched' }

$watch = Join-Path $root 'Sources\Watch\WatchChatView.swift'
$w = [System.IO.File]::ReadAllText($watch, [System.Text.Encoding]::UTF8)
if ($w -notmatch 'requestSync') {
    $w = $w.Replace('.onAppear { link.start() }', '.onAppear { link.start(); link.requestSync() }')
    [System.IO.File]::WriteAllText($watch, $w, $utf8)
    'Watch patched'
} else { 'Watch already patched' }

$ios = Join-Path $root 'Sources\iOS\ContentView.swift'
$x = [System.IO.File]::ReadAllText($ios, [System.Text.Encoding]::UTF8)
if ($x -notmatch 'refreshable') {
    $refresh = @'
            .refreshable {
                conversations = ConvoStore.load()
                PhoneLink.shared.flushConversations()
            }
            .navigationTitle(
'@
    $x = $x.Replace('            .navigationTitle(', $refresh, 1)
    [System.IO.File]::WriteAllText($ios, $x, $utf8)
    'iOS patched'
} else { 'iOS already patched' }
