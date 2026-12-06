# Generate windows/app.ico from the same design as packaging/voipdialer.svg:
# a teal rounded square with a white phone glyph.
#
# Requires .NET Framework's System.Drawing (present on Windows). Run once; the
# generated .ico is checked in and build-windows.ps1 only consumes it.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$outPath = Join-Path $PSScriptRoot 'app.ico'
$sizes = @(16, 24, 32, 48, 64, 128, 256)
$pngs = @()

function New-RoundedRectPath([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc($x, $y, $d, $d, 180, 90)
    $path.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $path.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
    $path.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

foreach ($size in $sizes) {
    $bmp = New-Object System.Drawing.Bitmap($size, $size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.Clear([System.Drawing.Color]::Transparent)

    $inset = [float]($size * 0.02)
    $box = [float]($size - 2 * $inset)
    $path = New-RoundedRectPath $inset $inset $box $box ([float]($size * 0.21875))
    $brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(15, 118, 110))
    $g.FillPath($brush, $path)

    $font = New-Object System.Drawing.Font('Segoe MDL2 Assets', [float]($size * 0.586),
        [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $format = New-Object System.Drawing.StringFormat
    $format.Alignment = [System.Drawing.StringAlignment]::Center
    $format.LineAlignment = [System.Drawing.StringAlignment]::Center
    $rect = New-Object System.Drawing.RectangleF(0, 0, $size, $size)
    $g.DrawString([string][char]0xE717, $font, [System.Drawing.Brushes]::White, $rect, $format)

    $stream = New-Object System.IO.MemoryStream
    $bmp.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
    $pngs += ,$stream.ToArray()

    $g.Dispose()
    $bmp.Dispose()
    $font.Dispose()
    $path.Dispose()
    $brush.Dispose()
    $format.Dispose()
}

$file = [System.IO.File]::Create($outPath)
$writer = New-Object System.IO.BinaryWriter($file)
$writer.Write([UInt16]0)                 # reserved
$writer.Write([UInt16]1)                 # icon
$writer.Write([UInt16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $size = $sizes[$i]
    $dim = if ($size -ge 256) { 0 } else { $size }
    $writer.Write([Byte]$dim)            # width (0 means 256)
    $writer.Write([Byte]$dim)            # height
    $writer.Write([Byte]0)               # palette count
    $writer.Write([Byte]0)               # reserved
    $writer.Write([UInt16]1)             # planes
    $writer.Write([UInt16]32)            # bits per pixel
    $writer.Write([UInt32]$pngs[$i].Length)
    $writer.Write([UInt32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($png in $pngs) {
    $writer.Write($png)
}
$writer.Close()
Write-Output "wrote $outPath"
