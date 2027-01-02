# Stabilis

Stabilis was called Margin during development (and briefly Bedrock): the Xcode project, targets, bundle ID (`com.mattbrown.margin`), iCloud container and App Group keep that name on purpose (changing them would orphan existing data). Everything a user sees says Stabilis.

A private, local-first daily budgeting app designed to reduce unnecessary spending without shame.

## Product idea
Margin answers one useful daily question: **What can I safely spend today and still hit my goals?**

- **Only money that has been received counts.** Booked jobs, scheduled transfers and Net not yet moved are shown separately as "Booked, not received yet" and never enter a total, verdict or warning
- Daily safe-to-spend number based on the flexible budget, the days left, and how much of the plan received pay covers so far
- True zero-based planning with a visible `Left to assign` balance
- Custom budget groups and editable line items
- Job-based intervention income with no assumed paycheck or payroll cycle
- Separate Gross (received by the business) and Net (actually transferred to personal) figures
- Separate business and personal income/expense ledgers; only personal Net funds the household plan
- Sinking funds with balances, targets, and monthly-needed guidance
- Bill due dates and an upcoming-bills view
- Monthly reports with business retained cash, personal margin, and ledger/category filters
- Real `.xlsx` export with Summary, Income & Jobs, Expenses, Budget, Category Totals, Job Profit, Mileage, and Schedule C worksheets
- Savings goals with progress tracking
- Optional read-only Plaid account linking for Bank of America and other supported institutions
- Connected balances, pending/posted handling, a review-before-import inbox, deduplication, and disconnect controls
- Manual/local budgeting remains fully usable without a bank connection
- Tracking from January 1: older bank transactions stay out of the review list, each account’s starting balance is recorded at the first sync, and the accounts you choose fund the first month (carried in, never counted as income)
- A year-so-far card in Reports (January 1 to December 31): income, business expenses, pay and personal spending by category
- iCloud backup and sync across iPhone and iPad (SwiftData + CloudKit), with Sign in with Apple for the bank service
- A six-month forecast of how far received money carries the plan ("What you've received covers your plan through March 12. The rest of March needs $4,200 more."), with booked work listed beside it and an "if it all pays on time" note
- Profit per job: tag business expenses to the job they served; per-job margin, and a year-to-date Schedule C summary in Reports and the Excel export
- Home-screen and lock-screen Safe to Spend widget, plus Siri/Shortcuts: "Log an expense in Stabilis", "What can I spend today in Stabilis"
- Sort with AI (optional): Claude suggests an income type (Interventions, Travel reimbursement, Coaching, Consulting) for each payment and a category for each purchase waiting for review; nothing is imported by itself
- "Can I afford it?": an on-device verdict for this month or a future month, from money already received, with an optional plain-English plan from Ask Stabilis (Claude) that only ever sees budget totals
- **Edit the budget** (Plan › Edit budget): add, rename, delete, regroup and reorder lines and groups; set due day, flexible/fixed/fund; add, edit and delete goals. A rename carries through everything keyed by that name (entries, splits, merchant rules, Net assignments, the debt plan line, Siri, export); deleting a line with history asks where its entries go
- **24-hour pause** (Today › 24-hour pause): park something you want, see the time left, get a reminder when the day is up, then record it as an expense, keep it on the list, or let it go, with a running total of money kept
- **Edit or reschedule a booking** (Plan › Forecast › Edit): change a booking's title, date, Gross and Net in place, keeping its payment link
- **Lean-month plan** (Plan › Forecast › Lean-month plan): mark lines that can wait; see what to trim, and by how much, to cover the first month that received money doesn't, in your own order — a suggestion only, applied and reversed by hand
- **Automatic bank sync**: checks connected banks when the app opens or returns to the foreground (throttled) and in the background, with a review badge on Today; nothing imports without a manual decision
- **Weekly check-in** (Today › Money tools › Week in review): a kind summary of the week's personal spending using the "This was necessary" answers, with an optional reminder on the first day of the week (Sunday in the US)
- **Mileage log** (Reports › Mileage): log drives for work and get the IRS standard mileage deduction by trip date, feeding job profit, the Schedule C car-and-truck line, and estimated taxes; flags business expenses that may double-count the standard rate
- **Split a purchase** across categories in Add or when editing an entry; every total that groups by category (safe-to-spend, reports, budget remaining, recurring, export, month close, widget, Siri) honors the split
- **App lock** (Settings › App lock): optional Face ID/Touch ID/Optic ID with the device passcode as fallback, off by default; hides contents in the app switcher and locks again after a short grace period
- Money tools (Today › Money tools):
  - **Steady paycheck**: turns job-based income into one monthly paycheck from an income buffer (suggested from the last 12 months of Net), with buffer runway and a month-by-month projection of the money in the buffer today
  - **Taxes**: quarterly estimated taxes from the business ledger (2026 and 2027 federal brackets and standard deductions, self-employment tax, optional simplified QBI, flat state rate, prior-year safe harbor), the share of each job's Gross to set aside, the due-date schedule, payments, and a tax reserve
  - **Assign Net**: every Net transfer gets a job — bills due before the next expected job first, then taxes, funds, the rest of the plan, and everyday money; extra goes to a chosen fund; each assignment can be undone. At the start of a month, last month's unspent flexible money can roll into a fund
  - **Debt payoff**: a fixed monthly debt payment (all minimums plus an extra amount); you choose which debt goes first (smallest balance, highest rate, highest interest cost, fastest freed-up cash flow, or your own order), and each paid-off debt's payment rolls into the next. Shows the debt-free date, interest, and savings versus minimums only
  - **Net worth**: what you own (entered or from connected accounts) minus what you owe, with a monthly trend
- Plan › Bills lists what's due before the next job pays and recurring charges found in your transactions (subscriptions, price increases, charges that may have stopped). A bill counts as paid once at least half of its planned amount is, since bills vary; with less, the rest stays due, so lower the plan if a bill really came to less than half. A part payment of under half made in the last days of the month before isn't credited to the next month's bill

### Native planning and reporting

- Tap **Safe to Spend** on Today to see how the number changed since yesterday. A comparison without a saved observation is labeled as an estimate.
- In **Plan › Forecast › What if a payment is late?**, choose a job, enter cash available for bills, and compare a two- or four-week delay with on-time payment. This is a what-if, so unlike everything else it uses booked pay.
- In **Reports › Month-end close**, reconcile both ledgers to their statements, match the month’s entries, and save or export a dated accountant copy. Revised closes preserve earlier copies.
- In **Reports › Quote a job**, select similar paid jobs, record their actual hours, and estimate a quote from job costs, target take-home per hour, and a chosen reserve percentage.

### How received money is counted

- Net counts from the day it reaches the personal account. A future-dated entry counts from its date.
- Each month's Net pays for that month's plan first; what's beyond the plan carries into the next. Net from the last five days of a month can help cover that month while it lasts; from the 1st, whatever of it wasn't spent or promised is for the new one.
- Money already spent, assigned, moved to a fund or set aside for tax doesn't carry, so a dollar that has gone never counts again (`NetCarry` in `ios/Margin/Logic/NetAllocation.swift`).
- A purchase from a sinking fund, or a tax payment, comes out of what was saved for it. Anything past that came out of Net, so it counts as gone.
- A fund's balance, once typed in this version, is taken as knowing about purchases recorded up to then; later ones come off it, and what the balance came down by is what the fund paid, the oldest first (Net paid the rest). A refund is in it as far as it's higher than those purchases would have left it (`FundBalance`). A balance never typed is taken as never lowered for a purchase.
- A tax payment bigger than the reserve takes the rest from Net. One in the tax planner and one on the tax line are taken for the same payment when they're the same size within a week.
- A sinking fund can pay for what its balance says it holds, or what the plan has put in it, whichever is more, but never both added together, since a balance kept up by hand already includes the plan's amount.
- A refund is matched to the purchase it undoes: same category, on or before its day, by title and amount where possible, else the latest big enough (of two equal charges in one month, one of those: a double charge). See `matchingRefunds` in `Ledger.swift`. One from an earlier month comes back as money to assign, or into the fund that paid, as far as this money paid for it. It never makes this month's everyday budget bigger or cancels out this month's own bill.
- Editing, adding, trimming or deleting a budget line counts from the current month on. Months gone by keep the plan they had, so an edit today never changes what earlier months left over. (Edits made before this was recorded, and lines still being set up in their first month, apply to earlier months too.) A deleted line keeps its own plan and purchases in the months it was in, even when they're listed under another line now. Deleting a fund, or making it a bill or everyday line, frees the Net that was put in it, unless its money moves to another fund or a goal. (With a goal of its name, what was moved there stays in the goal, and only the plan's amounts that nobody is known to have moved are free.) Net assigned this month to a line that needs less after an edit is free to assign again, but for what was spent. Spending past the plan, or on a line that's gone, comes off what's left to assign, unless Net was assigned for it. A refund goes back to what paid for the purchase: the fund, if the line was one then, or else Net. Each edit saves how its month had begun (`NetCarry.Checkpoint`, one `LineChange` record of kind `month` for each month with an edit), and later months are followed from there. Something recorded late for an earlier month still counts. Syncing never rewrites a saved month, since a device that has only part of the budget can't tell that from an edit. If two devices edit the plan in the same month before they sync, what both did counts. (Known limits: if one of those edits renamed a line, deleted it or changed its kind, a purchase recorded late for an earlier month after that, or one deleted, may count against the everyday leftover or what's left to assign, not its own fund; and one fund removed in two different ways can have its balance counted twice, until the balance is typed again. If both moved the same assigned Net and only sync after the month has ended, or one edits while the other's edit is half here, some of it can stay assigned twice, which shows less than you have. And if both put Net in the same fund before they sync, or each moved another fund into it, its balance keeps only one of the two amounts, until it's typed again: that also shows less.) Entries deleted from earlier months are noted (`LineChange` records of kind `entries`), so they aren't taken for ones that haven't arrived yet.
- Raising a fund's or goal's balance by hand asks whether the money came from Net recorded here. If so it's recorded like any other assignment, so it can't also be left to assign. What the fund held already without showing it (the plan's amount from earlier months, or a refund) isn't taken from this month's Net.
- Carried money and funds together are capped at what the account and the funds could really hold, followed day by day. Two simulators replay made-up histories with known cash to check it. Measured over six seeds of five kinds of life, all with far more refunds than normal, two histories in 150,000 came out high, by $25 at most. A fourth simulation adds typed balances, rollovers, tax payments and plan edits: what's left to spend was more than the money there once in 360,000 histories (by $55), and the total behind it (money, funds and reserve) was high in up to 4 in 1,000 of the hardest ones. The other direction is more common: in a third simulation with a few refunds a year, about 6% of people with a typed fund saw it hold over $50 less than it did, until they typed the balance again. What they can't see is a balance raised by hand that nobody said came from Net: that is taken as money saved before. (After a refund to a fund whose balance doesn't show it yet, a higher balance is taken as the refund first.) (One typed when nothing was left to assign isn't asked about.)
- Assigning Net to a fund moves no money by itself: if it was then spent on something else, the fund can't pay with it.
- Moving one fund into another puts both balances together as they really are now. If a savings goal has the deleted fund's name, the goal keeps the money, and this month's purchases go to the other fund without it: until the month ends the app can show less than you have (never more).
- Undoing an assignment gives back what the fund or goal still has. What its balance says is already spent stays assigned. The balance goes down by what's given back, also when it had been raised by hand.
- A paycheck from the income buffer counts as money that's here: the amount typed, or the suggested one once the buffer could pay it.
- Net saved beyond the plan (extra sent to a fund or goal) isn't available to the plan any more.
- A refund goes back to whatever paid: a fund, if it covered the purchase, or Net. If a bill's plan is lowered below what was already paid and one of those payments is refunded, what the bill was assigned past its plan still counts as used, so the app can show less than you have (never more).
- Safe to Spend is held to what received money covers after the rest of the plan. Whatever went past the plan (a bill higher than its line, next month's bill paid now) is gone from it too, in the forecast and coverage as well. The app says which it is: pay still to come, or money that went past the plan. What last month's plan left unspent, a paycheck from the income buffer, and Net assigned to everyday spending all count as here (the last only up to what's left once everything paid or assigned elsewhere is out). Last month's leftover isn't counted on top of a paycheck it was part of. A paycheck is taken at its word, since the buffer may hold money from before the app: if it was really made of what the plan had for a fund or taxes, and that is spent as well, today's amount can be too high (about 6 in 10,000 made-up histories with heavy fund and tax spending, by up to about $400). With no Net ever recorded, it goes by the plan alone.
- The tax planner still projects the year's profit from its pace so far, since that is an estimate of what will be owed, not money to spend.

## Interactive HTML prototype
Open `web/index.html` directly, or run:

```bash
cd web
python3 -m http.server 4173
```

Then visit `http://localhost:4173`. Data is saved to browser localStorage. The prototype exposes `resetDemo()` in its browser console to restore the sample state.

The HTML bank flow is an explicitly labeled interactive preview. It has no credential fields and never contacts a bank.

## Native iOS app
The SwiftUI source is in `ios/Margin`. It targets iOS 17 and uses SwiftData for on-device persistence.

The branded package includes a generated `Margin.xcodeproj`, so on Matt's MacBook it can be opened directly from:

```text
/Users/mattbrown/Documents/MarginBudget/Margin.xcodeproj
```

The Stabilis icon (a Roman gold coin — laurel wreath and an inscriptional S — on polished charcoal granite) is installed as the native `AppIcon` and appears in the Today header. It is rendered procedurally, so it can be rebuilt exactly: `design/icon-render/make-icon.sh` regenerates `design/Stabilis-App-Icon-1024.png`, the App Store icon and the in-app logo sizes.

If `project.yml` is changed later, regenerate the project with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
brew install xcodegen
cd MarginBudget
xcodegen generate
open Margin.xcodeproj
```

The native target resolves Plaid's official `LinkKit` Swift package. Real bank linking also requires the authenticated service in `backend/`.

## Apple Developer setup (required to build to a device)

The app now uses capabilities that need a paid Apple Developer team. In Xcode, select your team for **both** the `Margin` and `MarginWidget` targets, then make sure these identifiers exist (Xcode's Signing & Capabilities tab can create them):

| Capability | Identifier | Used for |
|---|---|---|
| iCloud › CloudKit | `iCloud.com.mattbrown.margin` | Backup and sync |
| App Groups (app and widget) | `group.com.mattbrown.margin` | Sharing today's numbers with the widget |
| Sign in with Apple | — | Signing in to the bank service and Ask Stabilis |
| Push Notifications (`aps-environment`) and Background Modes › Remote notifications | — | CloudKit sync pushes |

Before a TestFlight or App Store build, open the CloudKit Console and **deploy the schema from Development to Production**; otherwise production sync fails silently. New record types (FinanceSettings, Debt, Asset, NetWorthSnapshot, NetAllocation, EstimatedTaxPayment, MerchantRule, ClosedMonth, `MileageTrip`, `LineChange`, `OpeningBalance`) and new fields need this deploy too. Run the app once in Development after any model change so the schema is up to date.

The ten-features update (this PR) is additive only — no existing field was renamed, removed, retyped, or made unique, so upgrading never loses or changes existing data. New record types: `MileageTrip` (date, miles, isRoundTrip, purpose, destination, jobID, createdAt) and `LineChange` (id, kind, fromName, toName, removed, changedAt — one per rename/deletion of a budget line or goal, and one for each month the plan was edited in). New fields: `Transaction.splitsJSON` (optional); `BudgetCategory.sortOrder`, `.addedByHand`, `.canWait`, `.waitOrder`, `.leanOriginalLimit`, `.leanTrimmedLimit`, `.leanUntilMonthKey` (all defaulted), `.pastPlansJSON` (optional); `LineChange.pastPlansJSON`, `.movedEntriesJSON` and `.checkpointJSON` (optional); `SavingsGoal.addedByHand` (defaulted); `FinanceSettings.remindWeekly` and `.priorTaxYear` (defaulted); `BudgetCategory.fundBalanceDate` and `.fundPaidJSON` (optional); `NetAllocation.byHand`, `.paidOut` and `.movedFrom` (defaulted); `PauseItem.category`, `.status`, `.decidedAt` (the model itself predates this PR; these three fields are new and optional/defaulted). Deploy these to Production the same way as any other schema change.

If you change the bundle prefix, update `project.yml` (then run `xcodegen generate`), `ios/Margin/Margin.entitlements`, `ios/MarginWidget/MarginWidget.entitlements`, `WidgetSnapshot.appGroup`, and `APPLE_BUNDLE_ID` in `render.yaml` (otherwise the bank service refuses every sign-in). Without iCloud the app quietly keeps data on the device; sync can also be turned off in Settings.

New installs start with the starter budget only (no sample transactions), because with iCloud sync sample entries would reach every device.

## Tests

```bash
swift test            # money logic: safe-to-spend, forecast, job profit, Schedule C, affordability, debt payoff, taxes, paycheck, Net assignment, recurring, splits, mileage, pause, lean plan, weekly check-in, app lock, budget editing
cd backend && npm test
```

`Tests/MarginTests` (in-app unit tests on real SwiftData models, e.g. rename/delete propagation) and `Tests/MarginUITests` (drives the actual forms in a simulator) run inside Xcode — `-only-testing:MarginTests` or `-only-testing:MarginUITests` — since they need the full app target, not `swift test`.

## Continuous integration

`.github/workflows/ci.yml` runs on every pull request and push to main: `swift test`, the backend's `npm test` and `npm audit`, and an unsigned Xcode build of the app and widget (Release, generic iOS) plus `MarginTests` in a simulator. Nothing in CI signs, deploys, or uses secrets.

## Deploying the bank service (Render)

`render.yaml` sets up the service: Render > **New** > **Blueprint** > this repository. When asked, enter `PLAID_CLIENT_ID`, `PLAID_SECRET` (the production secret, or the sandbox one with `PLAID_ENV` set to `sandbox` for test banks), and `TOKEN_ENCRYPTION_KEY` (`openssl rand -hex 32`; keep a copy). `ANTHROPIC_API_KEY` turns on Ask Stabilis; without it, it answers that it isn’t set up. `APPLE_TEAM_ID`, `APPLE_KEY_ID` and `APPLE_PRIVATE_KEY` let deleting an account revoke its Apple sign-in, which App Review requires: set them before real people sign in, since earlier sign-ins can’t be revoked later. The rest is preset, except what OAuth banks (Bank of America among them) need in Plaid Production: the address in `PLAID_REDIRECT_URI` (`https://stabilisapp.com/plaid`) must be listed in the Plaid dashboard under Developers > API > Allowed redirect URIs before the service uses it, or Plaid refuses every new connection. It opens the app through the associated domain in `Margin.entitlements` and the website's `site/public/.well-known/apple-app-site-association`. Once it's live, put its `https://….onrender.com` address in the app's `MARGIN_API_BASE_URL` build setting.

## Secure bank service

The backend exchanges Plaid's one-time public tokens, encrypts long-lived access tokens with AES-256-GCM, and exposes authenticated read-only account, transaction-sync, and disconnect routes. Plaid credentials and access tokens are never returned to the app or written to logs.

Run its integration tests with:

```bash
cd backend
npm test
```

## Bank connection production gate

A live Bank of America connection requires a Plaid developer application, Production approval, an HTTPS backend deployment, and a real signed user session. Set the `MARGIN_API_BASE_URL` build setting (passed to the app through `ios/Margin/Info.plist`) to that deployment and provision the user session into iOS Keychain after authentication. Never place `PLAID_SECRET`, `MARGIN_JWT_SECRET`, or `TOKEN_ENCRYPTION_KEY` in the repository or iOS bundle.

## Privacy
Budgeting remains local-first. When bank sync is enabled, only the selected account metadata and transaction data needed for budgeting crosses the authenticated backend. Margin requests Plaid's `transactions` product only—never payments, transfers, identity, or money movement.
