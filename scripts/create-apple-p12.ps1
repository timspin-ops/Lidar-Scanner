<#
.SYNOPSIS
Creates a Certificate Signing Request (CSR) for Apple Developer, and later converts
Apple's downloaded distribution.cer into a .p12 + Base64 string for GitHub Secrets.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("CreateCSR", "MakeP12")]
    [string]$Action,

    [string]$Email = "you@example.com",
    [string]$CerPath = ".\ios_distribution.cer",
    [string]$KeyPath = ".\ios_distribution.key",
    [string]$P12Path = ".\ios_distribution.p12"
)

if (-not (Get-Command openssl -ErrorAction SilentlyContinue)) {
    Write-Error "OpenSSL was not found in PATH. Install Git for Windows (which includes openssl) or OpenSSL for Windows first."
    exit 1
}

if ($Action -eq "CreateCSR") {
    openssl genrsa -out $KeyPath 2048
    openssl req -new -key $KeyPath -out ".\CertificateSigningRequest.certSigningRequest" -subj "/emailAddress=$Email/CN=LumaScan Distribution/C=US"
    Write-Host "Created CertificateSigningRequest.certSigningRequest and $KeyPath"
    Write-Host "Upload CertificateSigningRequest.certSigningRequest to Apple Developer -> Certificates -> iOS Distribution."
}
elseif ($Action -eq "MakeP12") {
    if (-not (Test-Path $CerPath)) { Write-Error "Missing $CerPath"; exit 1 }
    if (-not (Test-Path $KeyPath)) { Write-Error "Missing $KeyPath"; exit 1 }

    openssl x509 -in $CerPath -inform DER -out ".\ios_distribution.pem" -outform PEM
    Write-Host "Enter an export password when prompted (you will save this same password as APPLE_CERT_PASSWORD in GitHub Secrets):"
    openssl pkcs12 -export -inkey $KeyPath -in ".\ios_distribution.pem" -out $P12Path

    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path $P12Path)))
    Set-Content -Path ".\APPLE_CERT_BASE64.txt" -Value $b64 -NoNewline
    Write-Host "Success! Saved $P12Path and APPLE_CERT_BASE64.txt (copy its contents into GitHub Secret APPLE_CERT_BASE64)."
}
