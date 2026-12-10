$ErrorActionPreference = 'Stop'
$path = 'D:\fish-tools\fish-watch\Sources\Shared\PhoneLink.swift'
$c = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
$old = @'
        if message["request"] as? String == "sync" {
            flushConversations()
            replyHandler?(["ok": true])
        }
'@
$new = @'
        if message["request"] as? String == "sync" {
            DispatchQueue.main.async { self.flushConversations() }
            replyHandler?(["ok": true])
        }
'@
if ($c.Contains($old)) {
    $c = $c.Replace($old, $new)
    [System.IO.File]::WriteAllText($path, $c, (New-Object System.Text.UTF8Encoding($false)))
    'patched'
} else { 'pattern not found' }
