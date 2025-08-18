Param(
    [string]$DefaultName = "raid_review",
    [string]$XmlFile = "Client/RAID-REVIEW.csproj"
)

# Extract default version and output path from .csproj
$OutputPath = Select-String -Path $XmlFile -Pattern "<OutputPath>(.*?)</OutputPath>" | ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() }
$DefaultVersion = Select-String -Path $XmlFile -Pattern "<AssemblyVersion>(.*?)</AssemblyVersion>" | ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() }

$CurrentDir = Get-Location

# Prompt for name and version
$Name = Read-Host "Please enter the name of your mod [$DefaultName]"
if ([string]::IsNullOrWhiteSpace($Name)) {
    $Name = $DefaultName
}

$Version = Read-Host "Please enter the version number of your mod [$DefaultVersion]"
if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = $DefaultVersion
}

$VersionedFolder = "${Name}__${Version}"
$DistFolder = "dist/${VersionedFolder}"

# Create the Distribution folder structure, remove old

if (Test-Path "dist/") { 
    Remove-Item -Recurse -Force "dist/"
}
$ServerPackageFolder = "${DistFolder}/user/mods/${VersionedFolder}"
New-Item -ItemType Directory -Force -Path $ServerPackageFolder | Out-Null

# Find 7z.exe, if available, for faster compression
$SevenZipCmd = (Get-Command 7z,7z.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $SevenZipCmd) {
    $pf = ${env:ProgramFiles}
    $alt = Join-Path $pf "7-Zip\7z.exe"
    if (Test-Path $alt) { 
        $SevenZipCmd = $alt 
    }
}

function Test-DockerReady {
    try {
        Write-Host "Checking Docker version..." -ForegroundColor Cyan
        docker version --format '{{.Server.APIVersion}}'
        Write-Host "Pre-pull Docker image for linux build..." -ForegroundColor Cyan
        docker pull node:20-bullseye # used later for building linux distribution
    } catch {
      throw "Docker version command failed. Ensure Docker is installed and running."
    }
}
# Check if Docker is ready
Test-DockerReady

function Compress-Build {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$ZipFile  # e.g. "dist\MyMod.zip"
    )

    if (-not (Test-Path $SourceDir)) { 
        throw "SourceDir not found: $SourceDir"
    }
    Push-Location $SourceDir

    if ($SevenZipCmd) {
        Write-Host ">> Using 7-Zip at: $SevenZipCmd" -ForegroundColor Yellow
        # Let 7z write directly to the console (no Start-Process, no Out-Null)
        # -tzip for a .zip; use -mx=9 for max compression; -r recursive
        $args = @("a","-tzip","-r","-mx=9", $ZipFile, "BepInEx", "user")
        & $SevenZipCmd @args
        if ($LASTEXITCODE -ne 0) {
            throw "7-Zip failed with exit code $LASTEXITCODE"
        }
    } else {
        Write-Host ">> 7-Zip not found; falling back to Compress-Archive" -ForegroundColor Yellow
        if (Test-Path $ZipFile) { 
            Write-Host "Removing existing zip file: $ZipFile" -ForegroundColor Yellow
            Remove-Item -Force $ZipFile
        }
        Compress-Archive -CompressionLevel Optimal -Force -DestinationPath $ZipFile -Path "BepInEx", "user"
    }
    Pop-Location

    
    # Verify and report size
    $fi = Get-Item (Join-Path $SourceDir $ZipFile)
    Write-Host ("Created: {0}  ({1:N0} bytes)" -f $fi.FullName, $fi.Length) -ForegroundColor Green
}

function Build-Windows {
    Write-Host "Starting - Windows Distribution" -ForegroundColor Cyan

    # Build server mod
    Write-Host ">> Building server mod for Windows"
    Push-Location Server
    npm run build-all # | Out-Null
    Pop-Location

    Write-Host "Move Server/dist/ files to ${ServerPackageFolder}" -ForegroundColor Green
    Remove-Item -Force Server/dist/*.zip -ErrorAction SilentlyContinue
    Copy-Item Server/dist/* $ServerPackageFolder -Recurse -Force -Exclude *.zip,*.tar.gz
    Remove-Item -Recurse -Force "${ServerPackageFolder}/tmp" -ErrorAction SilentlyContinue

    # Install node_modules in dist folder
    Push-Location $ServerPackageFolder
    npm install # | Out-Null
    Pop-Location

    # Build client mod
    Write-Host ">> Building client mod for Windows"
    Push-Location Client
    dotnet build # | Out-Null
    Pop-Location

    $ClientPackageFolder = "dist/${VersionedFolder}/BepInEx/plugins"
    New-Item -ItemType Directory -Force -Path $ClientPackageFolder | Out-Null

    Get-ChildItem "${OutputPath}/RAID_REVIEW*.dll" -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "Copying $($_.FullName) to $ClientPackageFolder"
        Copy-Item $_.FullName $ClientPackageFolder -Force
    }

    # Zip distribution
    Write-Host ">> Zipping Windows distribution"
    $WinZip = "${VersionedFolder}__windows.zip"
    Compress-Build -SourceDir "${DistFolder}" -ZipFile $WinZip

    Write-Host "Finished - Windows Distribution" -ForegroundColor Green
}

function Build-Linux {
    Write-Host "Starting - Linux Distribution" -ForegroundColor Cyan

    if (Get-Command docker -ErrorAction SilentlyContinue) {
        Write-Host "Docker is installed" -ForegroundColor Green
    } else {
        Write-Host "Docker not found. Unable to complete build for linux without docker." -ForegroundColor Red
        exit 1
    }

    $DistFolder = "dist/${VersionedFolder}"

    # Cleanup node_modules
    $ServerPackageFolder = "${DistFolder}/user/mods/${VersionedFolder}"
    if (Test-Path "${ServerPackageFolder}/node_modules") {
        Remove-Item -Recurse -Force "${ServerPackageFolder}/node_modules"
    }

    # Run Dockerized Linux build
    Write-Host ">> Running Docker container for Linux build"

    docker run --rm `
      -v "${CurrentDir}/${DistFolder}:/workspace/" `
      -w /workspace/ `
      node:20-bullseye bash -c "
        set -e
        echo '>>>> Installing linux node_modules dependencies'
        cd user/mods/${VersionedFolder}
        npm install --omit=dev > /dev/null
      "

    if ($LASTEXITCODE -ne 0) {
        Write-Host "[ERROR] Docker command failed with exit code $LASTEXITCODE" -ForegroundColor Red
        exit $LASTEXITCODE # stop the script so no broken zips are created
    }

    Write-Host "[OK] Docker build succeeded, continuing with packaging..."

    # Zip linux distribution on host (not inside container)
    $LinuxZip = "${VersionedFolder}__linux.zip"
    Write-Host ">> Zipping Linux distribution"
    Compress-Build -SourceDir "$DistFolder" -ZipFile $LinuxZip

    # Verify output
    Get-ChildItem "${CurrentDir}/dist" -Filter *.zip | Where-Object { $_.Name -like "*__linux.zip" } | Format-Table Name, Length

    Write-Host "Finished - Linux Distribution" -ForegroundColor Green
}

# Run both builds
Build-Windows
Build-Linux

Move-Item "${DistFolder}/*.zip" -Destination "dist/"

# Pause before exit
Write-Host "Press any key to exit..."
[void][System.Console]::ReadKey($true)
