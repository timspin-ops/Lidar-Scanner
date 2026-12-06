# TestFlight Setup Guide (Windows + GitHub Actions)

You do **not** need a Mac to build or upload **LumaScan** to TestFlight! GitHub Actions (`macos-latest`) compiles the Swift/Metal app, signs it, and uploads it directly to your App Store Connect account.

You only need **5 GitHub Secrets** (plus creating the App record in App Store Connect).

---

## Step 1: Register Bundle ID & Create App in App Store Connect

1. Go to **Apple Developer → Certificates, Identifiers & Profiles → Identifiers → +**
2. Choose **App IDs → App**, then enter:
   - **Description:** `LumaScan`
   - **Bundle ID (Explicit):** `com.timspinops.lumascan` *(or any unique reverse-domain ID you prefer — the workflow reads it automatically from your provisioning profile!)*
3. Click **Continue → Register**.
4. Now go to **App Store Connect → My Apps → + → New App**:
   - **Platforms:** iOS
   - **Name:** `LumaScan` (or `LumaScan 3D` if taken)
   - **Primary Language:** English
   - **Bundle ID:** select the one you just registered
   - **SKU:** `lumascan-001`
   - Click **Create**.

---

## Step 2: Get Your 3 App Store Connect API Key Secrets

1. In **App Store Connect → Users and Access → Integrations → App Store Connect API** (Team Keys tab), click **+ Generate API Key** (or reuse an existing **Admin / App Manager** key if you already made one for your other TestFlight apps!).
2. Name it `GitHub Actions`, set Access to **App Manager** (or **Admin**), and click **Generate**.
3. Copy these two values:
   - **Key ID** → GitHub Secret `ASC_KEY_ID`
   - **Issuer ID** (at the top of the page) → GitHub Secret `ASC_ISSUER_ID`
4. Download the `.p8` file (`AuthKey_XXXXXXXXXX.p8`) and base64-encode it in PowerShell:
   ```powershell
   [Convert]::ToBase64String([IO.File]::ReadAllBytes("C:\path\to\AuthKey_XXXXXXXXXX.p8")) | Set-Clipboard
   ```
   Paste into GitHub Secret `ASC_KEY_P8_BASE64`.

---

## Step 3: Get Your Distribution Certificate (`.p12`) Secret

*If you already have an Apple Distribution `.p12` from your other two TestFlight apps (`Guess the fart` / `Aurolit`), you can reuse that exact same `.p12` and password!*

Otherwise, create one on Windows in 2 minutes:
1. Run `.\scripts\create-apple-p12.ps1 -Action CreateCSR -Email "your-apple-id@email.com"`
2. In **Apple Developer → Certificates → + → Apple Distribution**, upload `CertificateSigningRequest.certSigningRequest` and download `ios_distribution.cer`.
3. Run `.\scripts\create-apple-p12.ps1 -Action MakeP12 -CerPath ".\ios_distribution.cer"` and enter a password when asked.
4. Copy:
   - Contents of `APPLE_CERT_BASE64.txt` → GitHub Secret `APPLE_CERT_BASE64`
   - The password you typed → GitHub Secret `APPLE_CERT_PASSWORD`

*(Delete the local `.key`, `.cer`, `.p12`, and `.txt` files once added to GitHub, or keep them somewhere safe outside the repo — `.gitignore` already ignores them.)*

---

## Step 4: Create the App Store Provisioning Profile Secret

1. Go to **Apple Developer → Profiles → +**.
2. Choose **Distribution → App Store Connect**, click **Continue**.
3. Select the **LumaScan** App ID you created in Step 1.
4. Select your **Apple Distribution** certificate.
5. Name it `LumaScan App Store` and click **Generate → Download**.
6. Base64-encode it in PowerShell:
   ```powershell
   [Convert]::ToBase64String([IO.File]::ReadAllBytes("C:\path\to\LumaScan_App_Store.mobileprovision")) | Set-Clipboard
   ```
   Paste into GitHub Secret `APPLE_PROVISIONING_PROFILE_BASE64`.

---

## Step 5: Add Secrets to GitHub & Run TestFlight Build

1. Open your repo on GitHub (`timspin-ops/Lidar-Scanner`) → **Settings → Secrets and variables → Actions → New repository secret**.
2. Add all 5 secrets:
   - `APPLE_CERT_BASE64`
   - `APPLE_CERT_PASSWORD`
   - `APPLE_PROVISIONING_PROFILE_BASE64`
   - `ASC_KEY_ID`
   - `ASC_ISSUER_ID`
   - `ASC_KEY_P8_BASE64`
   *(6 secrets total including the password!)*
3. Push this repository to `main` (the **iOS Build & Test** workflow will automatically compile & run unit tests).
4. Go to **Actions → Deploy to TestFlight → Run workflow**.
5. ~5 minutes later, the build appears in **App Store Connect → LumaScan → TestFlight**!
6. Add your wife's Apple ID email under **Internal Testing** (instant, no Apple Beta Review needed!) or **External Testing**, and she can install **LumaScan** from the TestFlight app on her LiDAR iPhone!
