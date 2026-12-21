# LrPad – build an unsigned .ipa with GitHub Actions

You do not need a Mac to get the .ipa. GitHub builds it for you.

## Step 1: Change the bundle ID (recommended)

Open `project.yml` and change this line to something unique to you:

    PRODUCT_BUNDLE_IDENTIFIER: com.example.lrpad

For example: `com.yourname.lrpad`

## Step 2: Create a GitHub repo and upload the files

1. Unzip the file. Everything is in one flat list, with no folders.
2. Go to https://github.com/new and create a new empty repository named `LrPad`. Do not add a README.
3. On the empty repo, click **uploading an existing file**, then drag in **all** the files from the unzipped folder (every `.swift` file, `project.yml`, `.gitignore`, `README.md`). Click **Commit changes**.
4. Create the workflow file. This is the only file that needs a folder path:
   - Click **Add file > Create new file**.
   - In the name box, type exactly: `.github/workflows/build.yml`
   - Open `build.yml` from the unzipped files, copy everything in it, and paste it into the big box.
   - Click **Commit changes**.

Using Git (recommended, because it includes the hidden `.github` folder):

    cd LrPad
    git init
    git add .
    git commit -m "Initial commit"
    git branch -M main
    git remote add origin https://github.com/YOUR-USERNAME/LrPad.git
    git push -u origin main

Replace `YOUR-USERNAME` with your GitHub username.

## Step 3: Run the build

1. Open your repo on GitHub and click the **Actions** tab.
2. Click **Build unsigned IPA** in the left column.
3. Click **Run workflow**, then **Run workflow** again.
4. Wait about 5 to 15 minutes. A green tick means it worked.

If the build was already started by your upload in Step 2, it will also appear in the list. You can just wait for it to finish.

## Step 4: Download the .ipa

1. Click the finished run (the green tick).
2. Scroll to the bottom to **Artifacts**.
3. Click **LrPad-ipa** to download `LrPad-unsigned.ipa`.

If the build fails, download **build-log** from the same page and check it for errors.

## Step 5: Install it on your device

The .ipa is **unsigned**, so iPhone and iPad will not install it directly. You need to sign it with your own Apple ID using a free sideloading tool, such as:

- **Sideloadly** (Windows or Mac): https://sideloadly.io
- **AltStore** (Windows or Mac): https://altstore.io

Connect your device, drag in `LrPad-unsigned.ipa`, and follow the prompts. Apps signed with a free Apple ID expire after 7 days and must be re-signed.

## Troubleshooting

- **"runner not found" or the job never starts:** in `.github/workflows/build.yml`, change `runs-on: macos-26` to `runs-on: macos-latest`.
- **Build fails with Swift or Xcode errors:** open `build-log` from the run's Artifacts and send the first red error line.
- **App needs iOS 18 or later** (set in `project.yml`) and runs on iPad.
