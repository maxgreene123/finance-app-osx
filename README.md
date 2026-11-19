# Finance for iPhone

Personal finance app in Swift for iOS 26. It shows balances and spending and categorizes transactions automatically, like the desktop Finance app.

## Setup

1. On [SimpleFIN Bridge](https://bridge.simplefin.org) ($1.50/month), add your banks and create an app connection. Copy the **setup token**.
2. Open Finance, paste the token, and tap **Connect**. To look around first, tap **Try With Demo Data**.

Finance syncs on launch when data is more than 4 hours old. Pull down to sync anytime.

## Categories

The first match wins: your manual choice, your rules, transfers, then the built-in merchant rules in `Packages/FinanceCore/Sources/FinanceCore/DefaultRules.swift`. When you change a category by hand, Finance offers to make it a rule. Transfers don't count as spending.

## Data

Finance keeps everything in `finance.db`, a SQLite file with the same schema as the desktop app. The SimpleFIN key is kept in the Keychain on this device only.

## Develop

```sh
open Finance.xcodeproj                  # app
cd Packages/FinanceCore && swift test   # tests
```

## Build

```sh
./scripts/build-ipa.sh                  # dist/Finance.ipa
```

The `.ipa` is unsigned. Sign it with your own certificate before installing. The bundle ID is `io.github.maxgreene123.Finance`.
