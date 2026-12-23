# Finance for iPhone and Mac

Personal finance app in Swift for iOS 26 and macOS 26. It shows balances and spending and categorizes transactions automatically.

Also available for [Linux](https://github.com/maxgreene123/finance-app-linux) and [Windows](https://github.com/maxgreene123/finance-app-windows). All versions use the same data.

## Setup

1. On [SimpleFIN Bridge](https://bridge.simplefin.org) ($1.50/month), add your banks and create an app connection. Copy the **setup token**.
2. Open Finance, paste the token, and click **Connect**. To look around first, click **Try With Demo Data**.

Finance syncs on launch when data is more than 4 hours old. On iPhone, pull down to sync. On Mac, press ⌘R. The first sync fetches the last 44 days.

On Mac, ⌘1 to ⌘4 switch tabs and ⌘F searches transactions. Search finds names, categories, notes, and amounts, such as `42.17`.

## Categories

The first match wins: your manual choice, your rules, transfers, then the built-in rules in `Packages/FinanceCore/Sources/FinanceCore/DefaultRules.swift`. When you change a category by hand, Finance offers to make it a rule. Transfers don't count as spending.

In the category picker, touch and hold a category (Control-click on Mac) to change its icon, or to rename or delete one you made. Deleting one also deletes its rules and categorizes its transactions again.

## Sync between devices

In Settings, under **Sync Between Devices**, set up the same place on your Mac and iPhone:

- **Choose iCloud Drive Folder…** and pick the same folder on each device.
- **Connect Nextcloud…**, enter your server and a folder (default `Finance`), and sign in in the browser. Finance gets an app password for that device and keeps it in the Keychain. **Change Folder…** moves sync to another folder in the same account without signing in again. **Stop Syncing** deletes it on the server. The server must use HTTPS.

Custom categories, icons, rules, and categories you pick by hand sync through it, and the newest change wins. Each device keeps its own SimpleFIN connection for bank data. Each device in two-way mode writes `finance-sync-<device id>.json` to the folder and keeps its sync state in `cloud-sync.json` next to `finance.db`.

Choose **Sync mode** before connecting or change it in Settings. **Two-way** shares edits with all devices. **Download only** applies published values to this device. Choose all devices for the newest change per item, or choose a single device to follow its copy. Local items absent from that copy stay on this device. Each publishing device keeps its own file. Older files show a device ID until the updated publisher syncs.

## Data

Data is in `finance.db`, a SQLite file with the same schema as the desktop apps. The SimpleFIN key is in the Keychain.

On Mac, the folder is `~/.config/finance-app`, as in the desktop app, so desktop data and its key carry over. Set `FINANCE_DATA_DIR` to use another folder.

## Develop

```sh
open Finance.xcodeproj                  # app
cd Packages/FinanceCore && swift test   # tests
```

## Build

```sh
./scripts/build-ipa.sh                  # dist/Finance.ipa (unsigned)
./scripts/build-mac.sh                  # dist/Finance.app, dist/Finance-mac.zip
```

Sign the `.ipa` with your own certificate before installing. The Mac app runs on this Mac only; re-sign it with your Developer ID to share it. The bundle ID is `io.github.maxgreene123.Finance`.
