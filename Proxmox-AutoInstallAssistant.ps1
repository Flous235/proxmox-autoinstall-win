<#
.SYNOPSIS
    Zero-dependency pure PowerShell port of Proxmox's proxmox-auto-install-assistant
    for embedding answer.toml directly into a Proxmox ISO (mode = "iso" only).

.DESCRIPTION
    Directly reads and patches ISO9660 + Rock Ridge (SUSP/RRIP) + optional Joliet
    images using only built-in .NET FileStream/BitConverter APIs.
    No xorriso.exe, WSL, Docker, or Add-Type compilation required.

    Workflow:
      - Verifies /auto-installer-capable exists
      - Embeds /auto-installer-mode.toml (mode = "iso", UTF-8 no BOM, LF)
      - Embeds /answer.toml (mandatory, UTF-8 no BOM, LF)
      - Optionally embeds /proxmox-first-boot (max 1 MiB, mode 0755)
      - Preserves boot images, El Torito records, and original ISO volume UUID
      - Updates PVD/SVD, Path Tables, immediate subdir '..' links, and MBR or GPT backup header
      - Self-verifies every injected file byte-for-byte after writing

    NOTE: Partition/HTTP fetch modes, Linux-only commands (device-info, device-match,
    system-info), --pxe, and full Rust schema/locale/crypt validation are not included.
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("prepare-iso", "inspect-iso", "validate-answer", "help")]
    [string]$Command = "help",

    [Alias("Input", "i")]
    [string]$InputPath,

    # prepare-iso options
    [string]$AnswerFile,
    [string]$OutputPath,
    [string]$OnFirstBoot,
    [int]$VlanId = 0,
    [string]$TmpDir,

    # inspect-iso options
    [switch]$ShowSensitive
)

$ErrorActionPreference = "Stop"
$script:VlanIdSpecified = $PSBoundParameters.ContainsKey("VlanId")

# Constants mirroring proxmox-installer-common / main.rs
$PROXMOX_ISO_FLAG         = "/auto-installer-capable"
$FIRST_BOOT_EXEC_NAME     = "proxmox-first-boot"
$FIRST_BOOT_EXEC_MAX_SIZE = 1MB
$SECTOR_SIZE              = 2048
$REDACTED                 = "<redacted>"

$ANSWER_SENSITIVE_FIELDS = @{
    "global" = @(
        "root-password", "root_password",
        "root-password-hashed", "root_password_hashed",
        "subscription-key", "subscription_key"
    )
    "post-installation-webhook" = @(
        "auth-token", "auth_token"
    )
}

# Precompute IEEE 802.3 CRC32 lookup table using Int64 to avoid PS 5.1 signed-int quirks
$script:Crc32Table = New-Object 'int64[]' 256
for ($i = 0; $i -lt 256; $i++) {
    [int64]$c = $i
    for ($j = 0; $j -lt 8; $j++) {
        if (($c -band 1L) -ne 0L) {
            $c = (($c -shr 1) -bxor 0xEDB88320L) -band 0xFFFFFFFFL
        }
        else {
            $c = ($c -shr 1) -band 0xFFFFFFFFL
        }
    }
    $script:Crc32Table[$i] = $c
}

function Show-Usage {
    @"
Proxmox Auto-Install Assistant for Windows (Pure PowerShell, ISO-Embed Only)

USAGE:
  .\Proxmox-AutoInstallAssistant-Pure.ps1 prepare-iso -InputPath <iso> -AnswerFile <answer.toml> [options]
  .\Proxmox-AutoInstallAssistant-Pure.ps1 inspect-iso -InputPath <iso> [-ShowSensitive]
  .\Proxmox-AutoInstallAssistant-Pure.ps1 validate-answer -InputPath <answer.toml>

PREPARE-ISO OPTIONS:
  -InputPath <path>         Source Proxmox ISO (must contain /auto-installer-capable)
  -AnswerFile <path>        Path to answer.toml to embed into the ISO root (required)
  -OutputPath <path>        Target ISO file (auto-named '<name>-auto-from-iso.iso' if omitted)
  -OnFirstBoot <path>       First-boot executable (max 1 MiB, stored as /proxmox-first-boot, mode 0755)
  -VlanId <2..4094>         Management/installer VLAN ID (PVE 9.3-1 / PDM 1.2-1 or newer)
  -TmpDir <dir>             Staging directory (defaults to input ISO directory)

INSPECT-ISO OPTIONS:
  -InputPath <path>         ISO file to inspect
  -ShowSensitive            Print passwords/tokens verbatim instead of <redacted>

VALIDATE-ANSWER OPTIONS:
  -InputPath <path>         answer.toml file to perform basic validation on
"@
}

# ==============================================================================
# Binary / Endian / CRC32 Helpers
# ==============================================================================

function Read-UInt32LE {
    param([byte[]]$Buf, [int]$Offset)
    return [uint32][BitConverter]::ToUInt32($Buf, $Offset)
}

function Read-UInt32BE {
    param([byte[]]$Buf, [int]$Offset)
    [int64]$v = ([int64]$Buf[$Offset] -shl 24) -bor
                ([int64]$Buf[$Offset + 1] -shl 16) -bor
                ([int64]$Buf[$Offset + 2] -shl 8) -bor
                [int64]$Buf[$Offset + 3]
    return [uint32]($v -band 0xFFFFFFFFL)
}

function Read-UInt64LE {
    param([byte[]]$Buf, [int]$Offset)
    return [uint64][BitConverter]::ToUInt64($Buf, $Offset)
}

function Write-UInt32LE {
    param([byte[]]$Buf, [int]$Offset, [uint32]$Value)
    $b = [BitConverter]::GetBytes($Value)
    [Array]::Copy($b, 0, $Buf, $Offset, 4)
}

function Write-UInt32BE {
    param([byte[]]$Buf, [int]$Offset, [uint32]$Value)
    $b = [BitConverter]::GetBytes($Value)
    $Buf[$Offset + 0] = $b[3]
    $Buf[$Offset + 1] = $b[2]
    $Buf[$Offset + 2] = $b[1]
    $Buf[$Offset + 3] = $b[0]
}

function Write-UInt64LE {
    param([byte[]]$Buf, [int]$Offset, [uint64]$Value)
    $b = [BitConverter]::GetBytes($Value)
    [Array]::Copy($b, 0, $Buf, $Offset, 8)
}

function Write-BothEndianUInt32 {
    param([byte[]]$Buf, [int]$Offset, [uint32]$Value)
    Write-UInt32LE -Buf $Buf -Offset $Offset -Value $Value
    Write-UInt32BE -Buf $Buf -Offset ($Offset + 4) -Value $Value
}

function Write-BothEndianUInt16 {
    param([byte[]]$Buf, [int]$Offset, [uint16]$Value)
    $b = [BitConverter]::GetBytes($Value)
    $Buf[$Offset + 0] = $b[0]
    $Buf[$Offset + 1] = $b[1]
    $Buf[$Offset + 2] = $b[1]
    $Buf[$Offset + 3] = $b[0]
}

function Get-Crc32 {
    param([byte[]]$Bytes, [int]$Offset, [int]$Length)
    [int64]$crc = 0xFFFFFFFFL
    $end = $Offset + $Length
    for ($i = $Offset; $i -lt $end; $i++) {
        $idx = [int](($crc -bxor [int64]$Bytes[$i]) -band 0xFFL)
        $crc = (($crc -shr 8) -bxor $script:Crc32Table[$idx]) -band 0xFFFFFFFFL
    }
    return [uint32](($crc -bxor 0xFFFFFFFFL) -band 0xFFFFFFFFL)
}

function Read-ExactAt {
    param([System.IO.FileStream]$Stream, [int64]$Offset, [int]$Length)
    if ($Offset -lt 0 -or ($Offset + $Length) -gt $Stream.Length) {
        throw "Attempted read past end of ISO file (offset=$Offset, length=$Length, fileSize=$($Stream.Length))."
    }
    [void]$Stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] $Length
    $readTotal = 0
    while ($readTotal -lt $Length) {
        $n = $Stream.Read($buf, $readTotal, $Length - $readTotal)
        if ($n -le 0) {
            throw "Unexpected EOF while reading ISO at offset $($Offset + $readTotal)."
        }
        $readTotal += $n
    }
    return ,$buf
}

function Write-ExactAt {
    param([System.IO.FileStream]$Stream, [int64]$Offset, [byte[]]$Bytes)
    [void]$Stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $Stream.Write($Bytes, 0, $Bytes.Length)
}

function Write-ZeroPadding {
    param([System.IO.FileStream]$Stream, [int]$Alignment)
    $rem = [int]($Stream.Length % $Alignment)
    if ($rem -ne 0) {
        $pad = New-Object byte[] ($Alignment - $rem)
        [void]$Stream.Seek(0, [System.IO.SeekOrigin]::End)
        $Stream.Write($pad, 0, $pad.Length)
    }
}

function Append-AlignedBlocks {
    param([System.IO.FileStream]$Stream, [byte[]]$Data, [int]$BlockSize = 2048)
    Write-ZeroPadding -Stream $Stream -Alignment $BlockSize
    $startOffset = $Stream.Length
    [void]$Stream.Seek(0, [System.IO.SeekOrigin]::End)
    if ($Data.Length -gt 0) {
        $Stream.Write($Data, 0, $Data.Length)
        $rem = $Data.Length % $BlockSize
        if ($rem -ne 0) {
            $pad = New-Object byte[] ($BlockSize - $rem)
            $Stream.Write($pad, 0, $pad.Length)
        }
    }
    else {
        # Allocate one zero block even for an empty file
        $pad = New-Object byte[] $BlockSize
        $Stream.Write($pad, 0, $pad.Length)
    }
    return [uint32]($startOffset / $BlockSize)
}

function Compare-ByteArrays {
    param([byte[]]$A, [byte[]]$B)
    $min = [math]::Min($A.Length, $B.Length)
    for ($i = 0; $i -lt $min; $i++) {
        if ($A[$i] -lt $B[$i]) { return -1 }
        if ($A[$i] -gt $B[$i]) { return 1 }
    }
    if ($A.Length -lt $B.Length) { return -1 }
    if ($A.Length -gt $B.Length) { return 1 }
    return 0
}

# ==============================================================================
# ISO9660 / Rock Ridge (SUSP/RRIP) / Joliet Helpers
# ==============================================================================

function Get-IsoDescriptors {
    param([System.IO.FileStream]$Stream)
    $pvd = $null
    $svd = $null

    for ($sector = 16; $sector -lt 64; $sector++) {
        $off = [int64]$sector * $SECTOR_SIZE
        if (($off + $SECTOR_SIZE) -gt $Stream.Length) { break }
        $vd = Read-ExactAt -Stream $Stream -Offset $off -Length $SECTOR_SIZE

        $id = [System.Text.Encoding]::ASCII.GetString($vd, 1, 5)
        if ($id -ne "CD001") {
            throw "Invalid ISO9660 Volume Descriptor identifier '$id' at sector $sector."
        }

        $vdType = [int]$vd[0]
        if ($vdType -eq 1 -and -not $pvd) {
            $blockSize = [int][BitConverter]::ToUInt16($vd, 128)
            if ($blockSize -ne $SECTOR_SIZE) {
                throw "Unsupported ISO9660 logical block size: $blockSize (expected 2048)."
            }
            $pvd = [PSCustomObject]@{
                Sector         = $sector
                Offset         = $off
                Bytes          = $vd
                VolSpaceSize   = (Read-UInt32LE -Buf $vd -Offset 80)
                PathTableSize  = (Read-UInt32LE -Buf $vd -Offset 132)
                PathTableL     = (Read-UInt32LE -Buf $vd -Offset 140)
                OptPathTableL  = (Read-UInt32LE -Buf $vd -Offset 144)
                PathTableM     = (Read-UInt32BE -Buf $vd -Offset 148)
                OptPathTableM  = (Read-UInt32BE -Buf $vd -Offset 152)
                RootLba        = (Read-UInt32LE -Buf $vd -Offset 158)
                RootLen        = (Read-UInt32LE -Buf $vd -Offset 166)
                IsJoliet       = $false
            }
        }
        elseif ($vdType -eq 2 -and -not $svd) {
            # Check for Joliet UCS-2 escape sequences: %/@, %/C, or %/E
            $esc0 = $vd[88]; $esc1 = $vd[89]; $esc2 = $vd[90]
            if ($esc0 -eq 0x25 -and $esc1 -eq 0x2F -and ($esc2 -in @(0x40, 0x43, 0x45))) {
                $svd = [PSCustomObject]@{
                    Sector         = $sector
                    Offset         = $off
                    Bytes          = $vd
                    VolSpaceSize   = (Read-UInt32LE -Buf $vd -Offset 80)
                    PathTableSize  = (Read-UInt32LE -Buf $vd -Offset 132)
                    PathTableL     = (Read-UInt32LE -Buf $vd -Offset 140)
                    OptPathTableL  = (Read-UInt32LE -Buf $vd -Offset 144)
                    PathTableM     = (Read-UInt32BE -Buf $vd -Offset 148)
                    OptPathTableM  = (Read-UInt32BE -Buf $vd -Offset 152)
                    RootLba        = (Read-UInt32LE -Buf $vd -Offset 158)
                    RootLen        = (Read-UInt32LE -Buf $vd -Offset 166)
                    IsJoliet       = $true
                }
            }
        }
        elseif ($vdType -eq 255) {
            break
        }
    }

    if (-not $pvd) {
        throw "Could not find ISO9660 Primary Volume Descriptor (PVD)."
    }

    return [PSCustomObject]@{
        PVD = $pvd
        SVD = $svd
    }
}

function Parse-SuspArea {
    param(
        [System.IO.FileStream]$Stream,
        [byte[]]$InitialBytes,
        [int]$Start,
        [int]$Length,
        [bool]$IsDotEntry,
        [int]$LenSkp
    )
    $nmBytes = New-Object System.Collections.Generic.List[byte]
    $hasSp = $false
    $foundLenSkp = $LenSkp
    $hasRr = $false
    $pxLen = 0
    $maxIno = [uint32]0
    $nmContinue = $false

    $queue = New-Object System.Collections.Generic.Queue[object]
    $initOffset = if ($IsDotEntry) { $Start } else { $Start + $LenSkp }
    $initLen = ($Start + $Length) - $initOffset
    if ($initLen -gt 0) {
        $queue.Enqueue([PSCustomObject]@{ Buf = $InitialBytes; Off = $initOffset; Len = $initLen })
    }

    $hops = 0
    while ($queue.Count -gt 0 -and $hops -lt 8) {
        $hops++
        $chunk = $queue.Dequeue()
        $buf = $chunk.Buf
        $pos = $chunk.Off
        $end = $chunk.Off + $chunk.Len

        while (($pos + 4) -le $end) {
            $sig0 = [char]$buf[$pos]
            $sig1 = [char]$buf[$pos + 1]
            $seLen = [int]$buf[$pos + 2]
            if ($seLen -lt 4 -or ($pos + $seLen) -gt $end) { break }
            $sig = "$sig0$sig1"

            switch ($sig) {
                "SP" {
                    if ($seLen -ge 7 -and $buf[$pos + 4] -eq 0xBE -and $buf[$pos + 5] -eq 0xEF) {
                        $hasSp = $true
                        $foundLenSkp = [int]$buf[$pos + 6]
                    }
                }
                "NM" {
                    $hasRr = $true
                    if ($seLen -gt 5) {
                        $flags = [int]$buf[$pos + 4]
                        for ($k = 5; $k -lt $seLen; $k++) {
                            $nmBytes.Add($buf[$pos + $k])
                        }
                        $nmContinue = (($flags -band 0x01) -ne 0)
                    }
                }
                "PX" {
                    $hasRr = $true
                    $pxLen = $seLen
                    if ($seLen -ge 44) {
                        $ino = Read-UInt32LE -Buf $buf -Offset ($pos + 36)
                        if ($ino -gt $maxIno) { $maxIno = $ino }
                    }
                }
                "CE" {
                    if ($seLen -ge 28) {
                        $ceLba = Read-UInt32LE -Buf $buf -Offset ($pos + 4)
                        $ceOff = Read-UInt32LE -Buf $buf -Offset ($pos + 12)
                        $ceLen = Read-UInt32LE -Buf $buf -Offset ($pos + 20)
                        if ($ceLen -gt 0 -and $ceLen -le 65536) {
                            $ceBuf = Read-ExactAt -Stream $Stream -Offset ([int64]$ceLba * $SECTOR_SIZE + [int64]$ceOff) -Length ([int]$ceLen)
                            $queue.Enqueue([PSCustomObject]@{ Buf = $ceBuf; Off = 0; Len = [int]$ceLen })
                        }
                    }
                }
                "ST" {
                    $pos = $end
                    continue
                }
            }

            $pos += $seLen
        }
    }

    $rrName = if ($nmBytes.Count -gt 0) {
        [System.Text.Encoding]::UTF8.GetString($nmBytes.ToArray())
    } else {
        $null
    }

    return [PSCustomObject]@{
        HasSp     = $hasSp
        LenSkp    = $foundLenSkp
        HasRr     = $hasRr
        PxLen     = $pxLen
        MaxIno    = $maxIno
        RrName    = $rrName
        NmOpen    = $nmContinue
    }
}

function Parse-DirectoryEntries {
    param(
        [System.IO.FileStream]$Stream,
        [uint32]$DirLba,
        [uint32]$DirLen,
        [bool]$IsJoliet
    )
    $dirBytes = Read-ExactAt -Stream $Stream -Offset ([int64]$DirLba * $SECTOR_SIZE) -Length ([int]$DirLen)
    $entries = New-Object System.Collections.Generic.List[object]

    $hasRockRidge = $false
    $lenSkp = 0
    $detectedPxLen = 0
    $maxIno = [uint32]0
    $jolietUsesSemicolon = $false

    $pos = 0
    while ($pos -lt $dirBytes.Length) {
        $lenDr = [int]$dirBytes[$pos]
        if ($lenDr -eq 0) {
            # Move to next 2048-byte sector boundary
            $nextSector = ([int][math]::Floor($pos / $SECTOR_SIZE) + 1) * $SECTOR_SIZE
            if ($nextSector -le $pos) { break }
            $pos = $nextSector
            continue
        }
        if (($pos + $lenDr) -gt $dirBytes.Length -or $lenDr -lt 34) {
            throw "Corrupted ISO9660 directory record at offset $pos (lenDr=$lenDr)."
        }

        $recBytes = New-Object byte[] $lenDr
        [Array]::Copy($dirBytes, $pos, $recBytes, 0, $lenDr)

        $extLba  = Read-UInt32LE -Buf $recBytes -Offset 2
        $dataLen = Read-UInt32LE -Buf $recBytes -Offset 10
        $flags   = [int]$recBytes[25]
        $lenFi   = [int]$recBytes[32]

        $fiBytes = New-Object byte[] $lenFi
        if ($lenFi -gt 0) {
            [Array]::Copy($recBytes, 33, $fiBytes, 0, $lenFi)
        }

        $isDot    = ($lenFi -eq 1 -and $fiBytes[0] -eq 0x00)
        $isDotDot = ($lenFi -eq 1 -and $fiBytes[0] -eq 0x01)

        $displayName = ""
        if ($isDot) {
            $displayName = "."
        }
        elseif ($isDotDot) {
            $displayName = ".."
        }
        elseif ($IsJoliet) {
            $rawJ = [System.Text.Encoding]::BigEndianUnicode.GetString($fiBytes)
            if ($rawJ.EndsWith(";1")) {
                $jolietUsesSemicolon = $true
                $displayName = $rawJ.Substring(0, $rawJ.Length - 2)
            }
            else {
                $displayName = $rawJ
            }
        }
        else {
            $rawIso = [System.Text.Encoding]::ASCII.GetString($fiBytes)
            $cleanIso = ($rawIso -replace ';\d+$', '')
            if ($cleanIso.EndsWith(".")) {
                $cleanIso = $cleanIso.Substring(0, $cleanIso.Length - 1)
            }
            $displayName = $cleanIso
        }

        # Parse System Use (SUSP / Rock Ridge) for non-Joliet directories
        if (-not $IsJoliet) {
            $padFi = if (($lenFi % 2) -eq 0) { 1 } else { 0 }
            $suStart = 33 + $lenFi + $padFi
            $suLen = $lenDr - $suStart
            if ($suLen -ge 4) {
                $susp = Parse-SuspArea -Stream $Stream -InitialBytes $recBytes -Start $suStart -Length $suLen `
                    -IsDotEntry $isDot -LenSkp $lenSkp
                if ($susp.HasSp) {
                    $hasRockRidge = $true
                    $lenSkp = $susp.LenSkp
                }
                if ($susp.HasRr) {
                    $hasRockRidge = $true
                }
                if ($susp.PxLen -gt 0 -and $detectedPxLen -eq 0) {
                    $detectedPxLen = $susp.PxLen
                }
                if ($susp.MaxIno -gt $maxIno) {
                    $maxIno = $susp.MaxIno
                }
                if ($susp.RrName -and -not $isDot -and -not $isDotDot) {
                    $displayName = $susp.RrName
                }
            }
        }

        $entries.Add([PSCustomObject]@{
            RawBytes    = $recBytes
            FileIdBytes = $fiBytes
            Flags       = $flags
            IsDir       = (($flags -band 0x02) -ne 0)
            IsMultiExt  = (($flags -band 0x80) -ne 0)
            ExtentLba   = $extLba
            DataLen     = $dataLen
            DisplayName = $displayName
            IsDot       = $isDot
            IsDotDot    = $isDotDot
        })

        $pos += $lenDr
    }

    if ($detectedPxLen -eq 0) { $detectedPxLen = 44 }

    return [PSCustomObject]@{
        Entries             = $entries
        HasRockRidge        = $hasRockRidge
        LenSkp              = $lenSkp
        PxLen               = $detectedPxLen
        MaxIno              = $maxIno
        JolietUsesSemicolon = $jolietUsesSemicolon
    }
}

function Find-IsoEntry {
    param([System.IO.FileStream]$Stream, $Descriptor, [string]$IsoPath)
    $parts = @($IsoPath.Trim('/') -split '/' | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) { return $null }

    $curLba = $Descriptor.RootLba
    $curLen = $Descriptor.RootLen

    for ($i = 0; $i -lt $parts.Count; $i++) {
        $seg = $parts[$i]
        $dir = Parse-DirectoryEntries -Stream $Stream -DirLba $curLba -DirLen $curLen -IsJoliet $Descriptor.IsJoliet
        $match = $dir.Entries | Where-Object {
            -not $_.IsDot -and -not $_.IsDotDot -and $_.DisplayName -ieq $seg
        } | Select-Object -First 1

        if (-not $match) { return $null }
        if ($match.IsMultiExt) {
            throw "Multi-extent ISO9660 file '$IsoPath' is not supported."
        }

        if ($i -eq ($parts.Count - 1)) {
            return $match
        }
        if (-not $match.IsDir) { return $null }
        $curLba = $match.ExtentLba
        $curLen = $match.DataLen
    }
    return $null
}

function Read-IsoFileBytes {
    param([System.IO.FileStream]$Stream, $Descriptor, [string]$IsoPath)
    $entry = Find-IsoEntry -Stream $Stream -Descriptor $Descriptor -IsoPath $IsoPath
    if (-not $entry) { return $null }
    if ($entry.IsDir) { throw "ISO path '$IsoPath' is a directory, not a file." }
    if ($entry.DataLen -eq 0) { return ,(New-Object byte[] 0) }
    $bytes = Read-ExactAt -Stream $Stream -Offset ([int64]$entry.ExtentLba * $SECTOR_SIZE) -Length ([int]$entry.DataLen)
    return ,$bytes
}

function New-IsoShortName {
    param([string]$Name, [System.Collections.Generic.HashSet[string]]$UsedNames)
    $dotIdx = $Name.LastIndexOf(".")
    if ($dotIdx -gt 0) {
        $rawBase = $Name.Substring(0, $dotIdx)
        $rawExt  = $Name.Substring($dotIdx + 1)
    }
    else {
        $rawBase = $Name
        $rawExt  = ""
    }

    $base = ($rawBase.ToUpperInvariant() -replace '[^A-Z0-9_]', '_')
    $ext  = ($rawExt.ToUpperInvariant() -replace '[^A-Z0-9_]', '_')
    if (-not $base) { $base = "FILE" }
    if ($base.Length -gt 8) { $base = $base.Substring(0, 8) }
    if ($ext.Length -gt 3)  { $ext  = $ext.Substring(0, 3) }

    $candidate = if ($ext) { "$base.$ext;1" } else { "$base;1" }
    $counter = 1
    while ($UsedNames.Contains($candidate)) {
        $suffix = "$counter"
        $maxBase = 8 - $suffix.Length
        $trimBase = if ($base.Length -gt $maxBase) { $base.Substring(0, $maxBase) } else { $base }
        $candidate = if ($ext) { "$trimBase$suffix.$ext;1" } else { "$trimBase$suffix;1" }
        $counter++
        if ($counter -gt 999) { throw "Could not generate unique ISO9660 short name for '$Name'." }
    }
    [void]$UsedNames.Add($candidate)
    return $candidate
}

function New-RockRidgeSystemUse {
    param(
        [string]$FileName,
        [uint32]$PosixMode,
        [uint32]$InodeNum,
        [int]$PxLen,
        [int]$LenSkp
    )
    $nameBytes = [System.Text.Encoding]::UTF8.GetBytes($FileName)
    $effectivePxLen = if ($PxLen -ge 44) { 44 } else { 36 }
    $nmLen = 5 + $nameBytes.Length

    $buf = New-Object byte[] ($LenSkp + $effectivePxLen + $nmLen)
    $off = $LenSkp

    # PX - POSIX File Attributes (RRIP 1.12 = 44 bytes, RRIP 1.09 = 36 bytes)
    $buf[$off + 0] = [byte][char]'P'
    $buf[$off + 1] = [byte][char]'X'
    $buf[$off + 2] = [byte]$effectivePxLen
    $buf[$off + 3] = 1
    Write-BothEndianUInt32 -Buf $buf -Offset ($off + 4)  -Value $PosixMode
    Write-BothEndianUInt32 -Buf $buf -Offset ($off + 12) -Value 1          # st_nlink
    Write-BothEndianUInt32 -Buf $buf -Offset ($off + 20) -Value 0          # st_uid
    Write-BothEndianUInt32 -Buf $buf -Offset ($off + 28) -Value 0          # st_gid
    if ($effectivePxLen -ge 44) {
        Write-BothEndianUInt32 -Buf $buf -Offset ($off + 36) -Value $InodeNum
    }
    $off += $effectivePxLen

    # NM - Alternate Name
    $buf[$off + 0] = [byte][char]'N'
    $buf[$off + 1] = [byte][char]'M'
    $buf[$off + 2] = [byte]$nmLen
    $buf[$off + 3] = 1
    $buf[$off + 4] = 0  # flags = full name
    [Array]::Copy($nameBytes, 0, $buf, $off + 5, $nameBytes.Length)

    return ,$buf
}

function New-DirectoryRecord {
    param(
        [byte[]]$FileIdBytes,
        [uint32]$ExtentLba,
        [uint32]$DataLen,
        [datetime]$UtcTime,
        [byte[]]$SystemUse
    )
    $lenFi = $FileIdBytes.Length
    $padFi = if (($lenFi % 2) -eq 0) { 1 } else { 0 }
    $suLen = if ($SystemUse) { $SystemUse.Length } else { 0 }
    $rawLen = 33 + $lenFi + $padFi + $suLen
    $totalLen = if (($rawLen % 2) -eq 1) { $rawLen + 1 } else { $rawLen }
    if ($totalLen -gt 254) {
        throw "ISO9660 directory record exceeds 254 bytes (got $totalLen)."
    }

    $rec = New-Object byte[] $totalLen
    $rec[0] = [byte]$totalLen
    $rec[1] = 0  # extended attribute record length
    Write-BothEndianUInt32 -Buf $rec -Offset 2  -Value $ExtentLba
    Write-BothEndianUInt32 -Buf $rec -Offset 10 -Value $DataLen

    $rec[18] = [byte]($UtcTime.Year - 1900)
    $rec[19] = [byte]$UtcTime.Month
    $rec[20] = [byte]$UtcTime.Day
    $rec[21] = [byte]$UtcTime.Hour
    $rec[22] = [byte]$UtcTime.Minute
    $rec[23] = [byte]$UtcTime.Second
    $rec[24] = 0  # UTC offset (15-min intervals)

    $rec[25] = 0  # regular file
    $rec[26] = 0  # file unit size
    $rec[27] = 0  # interleave gap size
    Write-BothEndianUInt16 -Buf $rec -Offset 28 -Value 1  # volume sequence number
    $rec[32] = [byte]$lenFi

    [Array]::Copy($FileIdBytes, 0, $rec, 33, $lenFi)
    if ($suLen -gt 0) {
        [Array]::Copy($SystemUse, 0, $rec, 33 + $lenFi + $padFi, $suLen)
    }

    return ,$rec
}

function Pack-DirectoryRecords {
    param([System.Collections.Generic.List[byte[]]]$Records)
    $out = New-Object System.Collections.Generic.List[byte]
    foreach ($rec in $Records) {
        $inSec = $out.Count % $SECTOR_SIZE
        if (($inSec + $rec.Length) -gt $SECTOR_SIZE) {
            $padCount = $SECTOR_SIZE - $inSec
            for ($p = 0; $p -lt $padCount; $p++) { $out.Add(0) }
        }
        foreach ($b in $rec) { $out.Add($b) }
    }
    $rem = $out.Count % $SECTOR_SIZE
    if ($rem -ne 0) {
        $padCount = $SECTOR_SIZE - $rem
        for ($p = 0; $p -lt $padCount; $p++) { $out.Add(0) }
    }
    return ,($out.ToArray())
}

function Update-PathTableRootLba {
    param(
        [System.IO.FileStream]$Stream,
        [uint32]$PtLba,
        [uint32]$OldRootLba,
        [uint32]$NewRootLba,
        [bool]$BigEndian
    )
    if ($PtLba -eq 0) { return }
    $off = [int64]$PtLba * $SECTOR_SIZE
    $ptEntry = Read-ExactAt -Stream $Stream -Offset $off -Length 10
    if ($ptEntry[0] -ne 1 -or $ptEntry[8] -ne 0) { return }

    $currentLba = if ($BigEndian) { Read-UInt32BE -Buf $ptEntry -Offset 2 } else { Read-UInt32LE -Buf $ptEntry -Offset 2 }
    if ($currentLba -ne $OldRootLba) { return }

    if ($BigEndian) {
        Write-UInt32BE -Buf $ptEntry -Offset 2 -Value $NewRootLba
    }
    else {
        Write-UInt32LE -Buf $ptEntry -Offset 2 -Value $NewRootLba
    }
    Write-ExactAt -Stream $Stream -Offset $off -Bytes $ptEntry
}

function Update-RootDirectory {
    param(
        [System.IO.FileStream]$Stream,
        $Descriptor,
        [array]$NewFiles,
        [datetime]$UtcTime
    )
    $parsed = Parse-DirectoryEntries -Stream $Stream -DirLba $Descriptor.RootLba -DirLen $Descriptor.RootLen -IsJoliet $Descriptor.IsJoliet

    $dotEntry = $parsed.Entries | Where-Object { $_.IsDot } | Select-Object -First 1
    $dotDotEntry = $parsed.Entries | Where-Object { $_.IsDotDot } | Select-Object -First 1
    if (-not $dotEntry -or -not $dotDotEntry) {
        throw "Root directory is missing '.' or '..' entries."
    }

    $newNameSet = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($nf in $NewFiles) {
        [void]$newNameSet.Add($nf.Name)
    }

    # Keep all existing entries except those being replaced by our injected files
    $otherEntries = New-Object System.Collections.Generic.List[object]
    $usedIsoNames = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $parsed.Entries) {
        if ($e.IsDot -or $e.IsDotDot) { continue }
        if ($newNameSet.Contains($e.DisplayName)) { continue }
        $otherEntries.Add([PSCustomObject]@{
            FileIdBytes = $e.FileIdBytes
            RawBytes    = $e.RawBytes
            IsDir       = $e.IsDir
            ExtentLba   = $e.ExtentLba
            DataLen     = $e.DataLen
        })
        if (-not $Descriptor.IsJoliet) {
            [void]$usedIsoNames.Add([System.Text.Encoding]::ASCII.GetString($e.FileIdBytes))
        }
    }

    # Build directory records for all newly appended files
    $nextIno = $parsed.MaxIno + 1
    foreach ($nf in $NewFiles) {
        if ($Descriptor.IsJoliet) {
            $jName = if ($parsed.JolietUsesSemicolon) { "$($nf.Name);1" } else { $nf.Name }
            $fiBytes = [System.Text.Encoding]::BigEndianUnicode.GetBytes($jName)
            if ($fiBytes.Length -gt 128) {
                throw "Joliet filename '$($nf.Name)' exceeds 64 UTF-16 characters."
            }
            $suspBytes = $null
        }
        else {
            $shortName = New-IsoShortName -Name $nf.Name -UsedNames $usedIsoNames
            $fiBytes = [System.Text.Encoding]::ASCII.GetBytes($shortName)
            $suspBytes = if ($parsed.HasRockRidge) {
                New-RockRidgeSystemUse -FileName $nf.Name -PosixMode $nf.PosixMode `
                    -InodeNum $nextIno -PxLen $parsed.PxLen -LenSkp $parsed.LenSkp
            } else {
                $null
            }
            $nextIno++
        }

        $rec = New-DirectoryRecord -FileIdBytes $fiBytes -ExtentLba $nf.ExtentLba `
            -DataLen ([uint32]$nf.Bytes.Length) -UtcTime $UtcTime -SystemUse $suspBytes

        $otherEntries.Add([PSCustomObject]@{
            FileIdBytes = $fiBytes
            RawBytes    = $rec
            IsDir       = $false
            ExtentLba   = $nf.ExtentLba
            DataLen     = [uint32]$nf.Bytes.Length
        })
    }

    # Insertion sort by FileIdentifier bytes (ECMA-119 section 9.3)
    for ($i = 1; $i -lt $otherEntries.Count; $i++) {
        $curr = $otherEntries[$i]
        $j = $i - 1
        while ($j -ge 0 -and (Compare-ByteArrays -A $otherEntries[$j].FileIdBytes -B $curr.FileIdBytes) -gt 0) {
            $otherEntries[$j + 1] = $otherEntries[$j]
            $j--
        }
        $otherEntries[$j + 1] = $curr
    }

    $dotBytes = New-Object byte[] $dotEntry.RawBytes.Length
    [Array]::Copy($dotEntry.RawBytes, $dotBytes, $dotBytes.Length)
    $dotDotBytes = New-Object byte[] $dotDotEntry.RawBytes.Length
    [Array]::Copy($dotDotEntry.RawBytes, $dotDotBytes, $dotDotBytes.Length)

    $allRecs = New-Object System.Collections.Generic.List[byte[]]
    $allRecs.Add($dotBytes)
    $allRecs.Add($dotDotBytes)
    foreach ($oe in $otherEntries) { $allRecs.Add($oe.RawBytes) }

    $packed = Pack-DirectoryRecords -Records $allRecs

    if ($packed.Length -le $Descriptor.RootLen) {
        $padded = New-Object byte[] $Descriptor.RootLen
        [Array]::Copy($packed, 0, $padded, 0, $packed.Length)
        Write-ExactAt -Stream $Stream -Offset ([int64]$Descriptor.RootLba * $SECTOR_SIZE) -Bytes $padded
        return "in-place"
    }

    # Relocate root directory to end of ISO
    $oldRootLba = $Descriptor.RootLba
    $newRootLen = [uint32]$packed.Length
    Write-ZeroPadding -Stream $Stream -Alignment $SECTOR_SIZE
    $newRootLba = [uint32]($Stream.Length / $SECTOR_SIZE)

    # Update '.' and '..' inside the relocated root directory
    Write-BothEndianUInt32 -Buf $packed -Offset 2  -Value $newRootLba
    Write-BothEndianUInt32 -Buf $packed -Offset 10 -Value $newRootLen
    $ddOff = [int]$packed[0]
    Write-BothEndianUInt32 -Buf $packed -Offset ($ddOff + 2)  -Value $newRootLba
    Write-BothEndianUInt32 -Buf $packed -Offset ($ddOff + 10) -Value $newRootLen

    [void]$Stream.Seek(0, [System.IO.SeekOrigin]::End)
    $Stream.Write($packed, 0, $packed.Length)

    # Update Volume Descriptor Root Directory Record (offset 156)
    Write-BothEndianUInt32 -Buf $Descriptor.Bytes -Offset 158 -Value $newRootLba
    Write-BothEndianUInt32 -Buf $Descriptor.Bytes -Offset 166 -Value $newRootLen
    Write-ExactAt -Stream $Stream -Offset $Descriptor.Offset -Bytes $Descriptor.Bytes
    $Descriptor.RootLba = $newRootLba
    $Descriptor.RootLen = $newRootLen

    # Update Type L and Type M Path Tables (entry 1 = root directory)
    Update-PathTableRootLba -Stream $Stream -PtLba $Descriptor.PathTableL    -OldRootLba $oldRootLba -NewRootLba $newRootLba -BigEndian $false
    Update-PathTableRootLba -Stream $Stream -PtLba $Descriptor.OptPathTableL -OldRootLba $oldRootLba -NewRootLba $newRootLba -BigEndian $false
    Update-PathTableRootLba -Stream $Stream -PtLba $Descriptor.PathTableM    -OldRootLba $oldRootLba -NewRootLba $newRootLba -BigEndian $true
    Update-PathTableRootLba -Stream $Stream -PtLba $Descriptor.OptPathTableM -OldRootLba $oldRootLba -NewRootLba $newRootLba -BigEndian $true

    # Update '..' entry in every immediate subdirectory of root
    foreach ($oe in $otherEntries) {
        if (-not $oe.IsDir -or $oe.DataLen -lt 68) { continue }
        $subOff = [int64]$oe.ExtentLba * $SECTOR_SIZE
        $subHead = Read-ExactAt -Stream $Stream -Offset $subOff -Length 512
        $firstLen = [int]$subHead[0]
        if ($firstLen -lt 34 -or ($firstLen + 34) -gt 512) { continue }
        $subDdLen = [int]$subHead[$firstLen]
        if ($subDdLen -lt 34 -or ($firstLen + $subDdLen) -gt 512) { continue }
        if ($subHead[$firstLen + 32] -ne 1 -or $subHead[$firstLen + 33] -ne 1) { continue }
        if ((Read-UInt32LE -Buf $subHead -Offset ($firstLen + 2)) -ne $oldRootLba) { continue }

        Write-BothEndianUInt32 -Buf $subHead -Offset ($firstLen + 2)  -Value $newRootLba
        Write-BothEndianUInt32 -Buf $subHead -Offset ($firstLen + 10) -Value $newRootLen
        Write-ExactAt -Stream $Stream -Offset $subOff -Bytes $subHead
    }

    return "relocated"
}

function Update-HybridSystemArea {
    param(
        [System.IO.FileStream]$Stream,
        [int64]$OrigFileSize
    )
    $origSectors512 = [uint64][math]::Floor($OrigFileSize / 512)
    $mbr = Read-ExactAt -Stream $Stream -Offset 0 -Length 512
    $hasMbrSig = ($mbr[510] -eq 0x55 -and $mbr[511] -eq 0xAA)

    # Check if LBA 1 holds a valid GPT header ("EFI PART")
    $gptHdr = Read-ExactAt -Stream $Stream -Offset 512 -Length 512
    $gptSig = [System.Text.Encoding]::ASCII.GetString($gptHdr, 0, 8)
    $hasValidGpt = $false
    if ($gptSig -eq "EFI PART") {
        $hdrSize = [int](Read-UInt32LE -Buf $gptHdr -Offset 12)
        if ($hdrSize -ge 92 -and $hdrSize -le 512) {
            $savedCrc = Read-UInt32LE -Buf $gptHdr -Offset 16
            Write-UInt32LE -Buf $gptHdr -Offset 16 -Value 0
            $calcCrc = Get-Crc32 -Bytes $gptHdr -Offset 0 -Length $hdrSize
            Write-UInt32LE -Buf $gptHdr -Offset 16 -Value $savedCrc
            if ($calcCrc -eq $savedCrc) {
                $hasValidGpt = $true
            }
        }
    }

    if ($hasValidGpt) {
        $hdrSize      = [int](Read-UInt32LE -Buf $gptHdr -Offset 12)
        $partEntryLba = Read-UInt64LE -Buf $gptHdr -Offset 72
        $numEntries   = Read-UInt32LE -Buf $gptHdr -Offset 80
        $entrySize    = Read-UInt32LE -Buf $gptHdr -Offset 84
        $arrayBytesLen = [int64]$numEntries * [int64]$entrySize

        if ($entrySize -ge 128 -and $numEntries -gt 0 -and $arrayBytesLen -le 1MB) {
            $entryArrayOffset = [int64]$partEntryLba * 512L
            if (($entryArrayOffset + $arrayBytesLen) -le $OrigFileSize) {
                $entryArray = Read-ExactAt -Stream $Stream -Offset $entryArrayOffset -Length ([int]$arrayBytesLen)
                $entryCrc = Get-Crc32 -Bytes $entryArray -Offset 0 -Length $entryArray.Length

                Write-ZeroPadding -Stream $Stream -Alignment 512
                $backupArrayLba = [uint64]($Stream.Length / 512L)
                $entrySectors = [uint64][math]::Ceiling($entryArray.Length / 512.0)
                [void]$Stream.Seek(0, [System.IO.SeekOrigin]::End)
                $Stream.Write($entryArray, 0, $entryArray.Length)
                Write-ZeroPadding -Stream $Stream -Alignment 512
                $newBackupLba = $backupArrayLba + $entrySectors
                $newLastUsable = $backupArrayLba - [uint64]1

                # Update primary GPT header
                Write-UInt64LE -Buf $gptHdr -Offset 32 -Value $newBackupLba
                Write-UInt64LE -Buf $gptHdr -Offset 48 -Value $newLastUsable
                Write-UInt32LE -Buf $gptHdr -Offset 88 -Value $entryCrc
                Write-UInt32LE -Buf $gptHdr -Offset 16 -Value 0
                $primCrc = Get-Crc32 -Bytes $gptHdr -Offset 0 -Length $hdrSize
                Write-UInt32LE -Buf $gptHdr -Offset 16 -Value $primCrc
                Write-ExactAt -Stream $Stream -Offset 512 -Bytes $gptHdr

                # Build and append backup GPT header
                $bakHdr = New-Object byte[] 512
                [Array]::Copy($gptHdr, $bakHdr, 512)
                Write-UInt64LE -Buf $bakHdr -Offset 24 -Value $newBackupLba
                Write-UInt64LE -Buf $bakHdr -Offset 32 -Value 1
                Write-UInt64LE -Buf $bakHdr -Offset 72 -Value $backupArrayLba
                Write-UInt32LE -Buf $bakHdr -Offset 16 -Value 0
                $bakCrc = Get-Crc32 -Bytes $bakHdr -Offset 0 -Length $hdrSize
                Write-UInt32LE -Buf $bakHdr -Offset 16 -Value $bakCrc
                [void]$Stream.Seek(0, [System.IO.SeekOrigin]::End)
                $Stream.Write($bakHdr, 0, 512)

                # Update protective MBR (type 0xEE) size if present
                if ($hasMbrSig) {
                    for ($s = 0; $s -lt 4; $s++) {
                        $off = 446 + ($s * 16)
                        if ($mbr[$off + 4] -eq 0xEE -and (Read-UInt32LE -Buf $mbr -Offset ($off + 8)) -eq 1) {
                            $newCount = [uint64][math]::Min($newBackupLba, [uint64][uint32]::MaxValue)
                            Write-UInt32LE -Buf $mbr -Offset ($off + 12) -Value ([uint32]$newCount)
                            Write-ExactAt -Stream $Stream -Offset 0 -Bytes $mbr
                            break
                        }
                    }
                }
                return "GPT backup relocated (LBA $newBackupLba)"
            }
        }
        return "GPT detected (left unchanged)"
    }

    # Pure MBR hybrid ISO: extend Partition 1 if it spanned to the exact old end of file
    if ($hasMbrSig -and ($OrigFileSize % 512L) -eq 0 -and ($Stream.Length % 512L) -eq 0) {
        $newSectors512 = [uint64]($Stream.Length / 512L)
        $mbrModified = $false
        for ($s = 0; $s -lt 4; $s++) {
            $off = 446 + ($s * 16)
            $pType = [int]$mbr[$off + 4]
            $start = [uint64](Read-UInt32LE -Buf $mbr -Offset ($off + 8))
            $count = [uint64](Read-UInt32LE -Buf $mbr -Offset ($off + 12))
            if ($count -gt 0 -and $start -le 1 -and ($pType -notin @(0xEE, 0xEF, 0x05, 0x0F))) {
                if (($start + $count) -eq $origSectors512 -and $newSectors512 -gt $start) {
                    $updatedCount = $newSectors512 - $start
                    if ($updatedCount -le [uint64][uint32]::MaxValue) {
                        Write-UInt32LE -Buf $mbr -Offset ($off + 12) -Value ([uint32]$updatedCount)
                        $mbrModified = $true
                    }
                }
            }
        }
        if ($mbrModified) {
            Write-ExactAt -Stream $Stream -Offset 0 -Bytes $mbr
            return "MBR ISO partition extended"
        }
    }

    return "unchanged"
}

# ==============================================================================
# TOML & Answer File Helpers
# ==============================================================================

function New-AutoInstallerModeToml {
    param([int]$Vlan = 0)
    # Keep default partition_label and empty [http] table so AutoInstSettings
    # deserialization in proxmox-auto-installer matches main.rs exactly.
    # Top-level keys MUST appear before [http] table header in TOML.
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('mode = "iso"')
    $lines.Add('partition_label = "proxmox-ais"')
    if ($Vlan -gt 0) {
        $lines.Add("vlan_id = $Vlan")
    }
    $lines.Add("")
    $lines.Add("[http]")
    return ($lines -join "`n") + "`n"
}

function Test-AnswerFileBasic {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Answer file not found: $Path"
    }

    $rawBytes = [System.IO.File]::ReadAllBytes($Path)
    if ($rawBytes.Length -eq 0) {
        throw "Answer file is empty: $Path"
    }

    $hasIssues = $false
    if ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
        Write-Warning "File contains a UTF-8 BOM. prepare-iso will strip it automatically when embedding."
    }

    $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $section = ""
    $seenSections = New-Object System.Collections.Generic.HashSet[string]
    $fqdnValue = $null

    foreach ($rawLine in ($text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line -eq "" -or $line.StartsWith("#")) { continue }

        if ($line -match '^\[([^\]]+)\]\s*(#.*)?$') {
            $section = $Matches[1].Trim()
            [void]$seenSections.Add($section)
            continue
        }

        if ($line -match '^([A-Za-z0-9_-]+)\s*=\s*(.+)$') {
            $key = $Matches[1]
            $val = $Matches[2].Trim()
            $isFilterSection = $section -in @("network.filter", "network.bond.filter", "disk-setup.filter")
            if (-not $isFilterSection -and $key.Contains("_")) {
                $kebab = $key.Replace("_", "-")
                Write-Warning "Section [$section] uses deprecated key '$key' (preferred since PVE 8.4-1: '$kebab')."
                $hasIssues = $true
            }
            if ($section -eq "global" -and $key -eq "fqdn") {
                $fqdnValue = ($val -replace '#.*$', '').Trim().Trim('"', "'")
            }
        }
    }

    foreach ($req in @("global", "network", "disk-setup")) {
        if (-not $seenSections.Contains($req)) {
            Write-Warning "Missing expected section [$req]."
            $hasIssues = $true
        }
    }
    if ($fqdnValue -and -not $fqdnValue.Contains(".")) {
        Write-Warning "global.fqdn ('$fqdnValue') should be a fully qualified domain name containing a dot."
        $hasIssues = $true
    }

    return (-not $hasIssues)
}

function Parse-KeyValueLines {
    param([string]$Text)
    $map = @{}
    foreach ($line in ($Text -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith("#")) { continue }
        $idx = $t.IndexOf("=")
        if ($idx -le 0) { continue }
        $k = $t.Substring(0, $idx).Trim()
        $v = $t.Substring($idx + 1).Trim().Trim("'", '"')
        $map[$k] = $v
    }
    return $map
}

function Parse-SimpleModeToml {
    param([string]$Text)
    $result = @{
        mode    = $null
        vlan_id = $null
    }
    $section = ""
    foreach ($rawLine in ($Text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }
        if ($line -match '^\[([^\]]+)\]') {
            $section = $Matches[1].Trim()
            continue
        }
        if ($section -eq "" -and $line -match '^([A-Za-z0-9_-]+)\s*=\s*(.+)$') {
            $k = $Matches[1]
            $v = ($Matches[2] -replace '\s+#.*$', '').Trim().Trim('"', "'")
            if ($k -in @("mode", "vlan_id")) {
                $result[$k] = $v
            }
        }
    }
    return [PSCustomObject]$result
}

function Format-RedactedAnswerToml {
    param([string]$Text, [bool]$Redact)
    if (-not $Redact) { return $Text }
    $section = ""
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($rawLine in ($Text -split "`r?`n")) {
        $trimmed = $rawLine.Trim()
        if ($trimmed -match '^\[([^\]]+)\]') {
            $section = $Matches[1].Trim()
            $out.Add($rawLine)
            continue
        }
        if ($ANSWER_SENSITIVE_FIELDS.ContainsKey($section) -and $rawLine -match '^(\s*)([A-Za-z0-9_-]+)(\s*=\s*)(.+)$') {
            $indent = $Matches[1]; $key = $Matches[2]; $eq = $Matches[3]
            if ($ANSWER_SENSITIVE_FIELDS[$section] -contains $key) {
                $out.Add("$indent$key$eq`"$REDACTED`"")
                continue
            }
        }
        $out.Add($rawLine)
    }
    return ($out -join "`n")
}

function Get-FinalIsoLocation {
    param([string]$SourceIso, [string]$ExplicitOut)
    if ($ExplicitOut) { return [System.IO.Path]::GetFullPath($ExplicitOut) }
    $dir = [System.IO.Path]::GetDirectoryName($SourceIso)
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($SourceIso)
    return (Join-Path $dir "$stem-auto-from-iso.iso")
}

# ==============================================================================
# Commands
# ==============================================================================

function Invoke-PrepareIso {
    if (-not $InputPath) { throw "Missing -InputPath." }
    if (-not $AnswerFile) {
        throw "Missing -AnswerFile. Only embedding the answer file directly into the ISO is supported."
    }

    $inputFull = (Resolve-Path -LiteralPath $InputPath -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath $inputFull -PathType Leaf)) {
        throw "Source ISO file does not exist: $inputFull"
    }
    if ($script:VlanIdSpecified -and ($VlanId -lt 2 -or $VlanId -gt 4094)) {
        throw "-VlanId must be between 2 and 4094."
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $filesToInject = New-Object System.Collections.Generic.List[object]

    $modeToml = New-AutoInstallerModeToml -Vlan $VlanId
    $filesToInject.Add([PSCustomObject]@{
        Name      = "auto-installer-mode.toml"
        Bytes     = $utf8NoBom.GetBytes($modeToml)
        PosixMode = [uint32]0x81A4  # 0100644
        ExtentLba = [uint32]0
    })

    $answerFull = (Resolve-Path -LiteralPath $AnswerFile -ErrorAction Stop).Path
    Write-Host "Checking provided answer file (basic checks)..." -ForegroundColor Gray
    $null = Test-AnswerFileBasic -Path $answerFull
    $normalized = [System.IO.File]::ReadAllText($answerFull, [System.Text.Encoding]::UTF8) -replace "\r\n?", "`n"
    $filesToInject.Add([PSCustomObject]@{
        Name      = "answer.toml"
        Bytes     = $utf8NoBom.GetBytes($normalized)
        PosixMode = [uint32]0x81A4  # 0100644
        ExtentLba = [uint32]0
    })

    if ($OnFirstBoot) {
        $firstBootFull = (Resolve-Path -LiteralPath $OnFirstBoot -ErrorAction Stop).Path
        $fbBytes = [System.IO.File]::ReadAllBytes($firstBootFull)
        if ($fbBytes.Length -gt $FIRST_BOOT_EXEC_MAX_SIZE) {
            throw "Maximum file size for -OnFirstBoot executable is 1 MiB (got $($fbBytes.Length) bytes)."
        }
        $filesToInject.Add([PSCustomObject]@{
            Name      = $FIRST_BOOT_EXEC_NAME
            Bytes     = $fbBytes
            PosixMode = [uint32]0x81ED  # 0100755 (executable)
            ExtentLba = [uint32]0
        })
    }

    $targetIso = Get-FinalIsoLocation -SourceIso $inputFull -ExplicitOut $OutputPath
    if ((Test-Path -LiteralPath $targetIso) -and -not (Test-Path -LiteralPath $targetIso -PathType Leaf)) {
        throw "Output path exists and is not a file: $targetIso"
    }

    $stageDir = if ($TmpDir) {
        (Resolve-Path -LiteralPath $TmpDir -ErrorAction Stop).Path
    } else {
        [System.IO.Path]::GetDirectoryName($inputFull)
    }

    $targetName = [System.IO.Path]::GetFileName($targetIso)
    $tmpIso = Join-Path $stageDir "$targetName.tmp"
    $utcNow = [datetime]::UtcNow

    try {
        Write-Host "[1/4] Copying source ISO to temporary location..." -ForegroundColor Green
        Copy-Item -LiteralPath $inputFull -Destination $tmpIso -Force
        $tmpItem = Get-Item -LiteralPath $tmpIso
        if ($tmpItem.IsReadOnly) { $tmpItem.IsReadOnly = $false }

        Write-Host "[2/4] Patching ISO9660/Rock Ridge image (embedding /answer.toml)..." -ForegroundColor Green
        $fs = New-Object System.IO.FileStream(
            $tmpIso,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
        try {
            $desc = Get-IsoDescriptors -Stream $fs
            $capEntry = Find-IsoEntry -Stream $fs -Descriptor $desc.PVD -IsoPath $PROXMOX_ISO_FLAG
            if (-not $capEntry) {
                throw "The source ISO is not capable of automated installation (missing $PROXMOX_ISO_FLAG). Use a newer Proxmox ISO."
            }

            $origFileSize = $fs.Length
            Write-ZeroPadding -Stream $fs -Alignment $SECTOR_SIZE

            foreach ($f in $filesToInject) {
                $f.ExtentLba = Append-AlignedBlocks -Stream $fs -Data $f.Bytes -BlockSize $SECTOR_SIZE
            }

            $pvdMode = Update-RootDirectory -Stream $fs -Descriptor $desc.PVD -NewFiles $filesToInject -UtcTime $utcNow
            $svdMode = if ($desc.SVD) {
                Update-RootDirectory -Stream $fs -Descriptor $desc.SVD -NewFiles $filesToInject -UtcTime $utcNow
            } else {
                "none"
            }

            Write-ZeroPadding -Stream $fs -Alignment $SECTOR_SIZE
            $newVolBlocks = [uint32]($fs.Length / $SECTOR_SIZE)
            Write-BothEndianUInt32 -Buf $desc.PVD.Bytes -Offset 80 -Value $newVolBlocks
            Write-ExactAt -Stream $fs -Offset $desc.PVD.Offset -Bytes $desc.PVD.Bytes
            if ($desc.SVD) {
                Write-BothEndianUInt32 -Buf $desc.SVD.Bytes -Offset 80 -Value $newVolBlocks
                Write-ExactAt -Stream $fs -Offset $desc.SVD.Offset -Bytes $desc.SVD.Bytes
            }

            $sysAreaNote = Update-HybridSystemArea -Stream $fs -OrigFileSize $origFileSize
            $fs.Flush()

            Write-Host "      PVD root dir : $pvdMode" -ForegroundColor Gray
            Write-Host "      Joliet dir   : $svdMode" -ForegroundColor Gray
            Write-Host "      System area  : $sysAreaNote" -ForegroundColor Gray
        }
        finally {
            $fs.Dispose()
        }

        Write-Host "[3/4] Self-verifying injected files inside patched ISO..." -ForegroundColor Green
        $vfs = New-Object System.IO.FileStream(
            $tmpIso,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read
        )
        try {
            $vDesc = Get-IsoDescriptors -Stream $vfs
            foreach ($f in $filesToInject) {
                $readBack = Read-IsoFileBytes -Stream $vfs -Descriptor $vDesc.PVD -IsoPath "/$($f.Name)"
                if ($null -eq $readBack -or $readBack.Length -ne $f.Bytes.Length) {
                    throw "Self-verification failed for '/$($f.Name)' (size mismatch)."
                }
                for ($k = 0; $k -lt $f.Bytes.Length; $k++) {
                    if ($readBack[$k] -ne $f.Bytes[$k]) {
                        throw "Self-verification failed for '/$($f.Name)' (byte mismatch at offset $k)."
                    }
                }
            }
        }
        finally {
            $vfs.Dispose()
        }

        Write-Host "[4/4] Moving prepared ISO to target location..." -ForegroundColor Green
        Copy-Item -LiteralPath $tmpIso -Destination $targetIso -Force
        Write-Host ""
        Write-Host "SUCCESS! Final ISO is available at:" -ForegroundColor Green
        Write-Host "  $targetIso"
    }
    finally {
        if (Test-Path -LiteralPath $tmpIso) {
            Remove-Item -LiteralPath $tmpIso -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-InspectIso {
    if (-not $InputPath) { throw "Missing -InputPath." }
    $inputFull = (Resolve-Path -LiteralPath $InputPath -ErrorAction Stop).Path

    $fs = New-Object System.IO.FileStream(
        $inputFull,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read
    )
    try {
        $desc = Get-IsoDescriptors -Stream $fs
        Write-Host "Source ISO:    $inputFull"

        $diskInfoBytes = Read-IsoFileBytes -Stream $fs -Descriptor $desc.PVD -IsoPath "/.disk/info"
        if ($null -eq $diskInfoBytes) {
            throw "/.disk/info is missing; '$inputFull' is not a recognized installer ISO."
        }
        $info = Parse-KeyValueLines -Text ([System.Text.Encoding]::UTF8.GetString($diskInfoBytes))
        $productLong = if ($info.ContainsKey("PRODUCTLONG")) { $info["PRODUCTLONG"] } else { "" }
        if (-not $productLong.StartsWith("Proxmox")) {
            throw "PRODUCTLONG='$productLong' in /.disk/info does not look like a Proxmox installer ISO."
        }
        $release = if ($info.ContainsKey("RELEASE")) { $info["RELEASE"] } else { "?" }
        $isoRel = if ($info.ContainsKey("ISORELEASE") -and $info["ISORELEASE"]) { "-$($info['ISORELEASE'])" } else { "" }
        Write-Host "Product:       $productLong $release$isoRel"

        $capEntry = Find-IsoEntry -Stream $fs -Descriptor $desc.PVD -IsoPath $PROXMOX_ISO_FLAG
        Write-Host "Auto-capable:  $(if ($capEntry) { 'yes' } else { 'no' })"

        $modeBytes = Read-IsoFileBytes -Stream $fs -Descriptor $desc.PVD -IsoPath "/auto-installer-mode.toml"
        if ($null -eq $modeBytes) {
            Write-Host "Auto-install:  not configured (use 'prepare-iso' to enable)"
            return
        }

        Write-Host "Auto-install:  enabled"
        $settings = Parse-SimpleModeToml -Text ([System.Text.Encoding]::UTF8.GetString($modeBytes))
        Write-Host "Fetch mode:    $($settings.mode)"
        if ($settings.vlan_id) { Write-Host "VLAN tag:      $($settings.vlan_id)" }

        if ($settings.mode -ne "iso") {
            Write-Warning "This ISO uses fetch mode '$($settings.mode)' instead of 'iso'. Re-run 'prepare-iso' with -AnswerFile to embed the answer file into the ISO."
            return
        }

        $answerBytes = Read-IsoFileBytes -Stream $fs -Descriptor $desc.PVD -IsoPath "/answer.toml"
        if ($null -eq $answerBytes) {
            throw "Auto-install mode is 'iso' but /answer.toml is not present in the ISO."
        }
        $answerText = [System.Text.Encoding]::UTF8.GetString($answerBytes)
        Write-Host ""
        Write-Host "Embedded answer file (/answer.toml):"
        Write-Host (Format-RedactedAnswerToml -Text $answerText -Redact (-not $ShowSensitive))
    }
    finally {
        $fs.Dispose()
    }
}

try {
    switch ($Command) {
        "prepare-iso"     { Invoke-PrepareIso }
        "inspect-iso"     { Invoke-InspectIso }
        "validate-answer" {
            if (-not $InputPath) { throw "Missing -InputPath." }
            $ok = Test-AnswerFileBasic -Path (Resolve-Path -LiteralPath $InputPath).Path
            if ($ok) {
                Write-Host "Basic checks passed (note: full TOML schema/locale validation requires the Linux binary)." -ForegroundColor Green
            }
            else {
                throw "Basic checks found issues in the answer file (see warnings above)."
            }
        }
        default { Show-Usage }
    }
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
