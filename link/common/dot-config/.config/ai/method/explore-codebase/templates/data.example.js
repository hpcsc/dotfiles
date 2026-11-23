// A fictional shop that shows every block type. Copy the shapes, not the content.
(() => {
const N = [];
const add = (kind, id, name, o = {}) => N.push({ kind, id, name, ...o });

/* areas: one node for each box on the root map */
add("area", "m.users", "Shoppers and staff", { plain: true, sum: "Shoppers buy in the browser. Staff manage stock and refunds in the admin pages.", rel: ["m.web"] });
add("area", "m.web", "Web layer", { plain: true, file: "lib/shop_web/router.ex", sum: "The router, the pages, and the webhook controller. Every page checks a permission.", rel: ["r.checkout", "r.orders", "c.webhooks", "p.auth"] });
add("area", "m.core", "Core modules", { plain: true, file: "lib/shop/", sum: "Orders, payments, stock, and accounts. Every public function takes the current scope first.", rel: ["x.orders", "x.payments", "x.stock", "x.accounts"] });
add("area", "m.jobs", "Background jobs", { plain: true, file: "config/config.exs", sum: "Three queues run five workers. A cron plugin starts two of them.", facts: [["Queues", "`default` 5, `billing` 2, `mailers` 3"], ["UI", "the job dashboard at `/admin/jobs`"]], rel: ["w.charge", "w.receipt"] });
add("area", "m.db", "Postgres", { plain: true, file: "lib/shop/repo.ex", short: "Postgres", sum: "One database. Jobs live in the same database as the orders." });
add("area", "o.cron", "Cron plugin", { plain: true, file: "config/config.exs", section: "jobs", sum: "Inserts a job for each crontab entry when its minute comes." });

/* outside systems */
add("ext", "e.stripe", "Stripe", { plain: true, sum: "Takes the card payment and sends payment webhooks back.", rel: ["x.payments", "c.webhooks"] });
add("ext", "e.mail", "Postmark", { plain: true, sum: "Sends the receipt emails." });

/* engineering rules worth knowing */
add("law", "l.money", "Money in minor units", { plain: true, file: "AGENTS.md", sum: "Every amount is an integer of cents. No float holds money.", rel: ["x.payments"] });

/* web */
add("page", "r.checkout", "ShopWeb.CheckoutLive", { short: "CheckoutLive", file: "lib/shop_web/live/checkout_live.ex", sum: "The checkout page. It reserves stock, takes the card, and places the order.",
  facts: [["Route", "`/checkout`"], ["Permission", "signed-in shopper"], ["Writes", "[[x.orders]] `place/2`"]], notes: ["`pay` checks the cart again on its first line."], notesTitle: "Events" });
add("page", "r.orders", "ShopWeb.OrdersLive", { short: "OrdersLive", file: "lib/shop_web/live/orders_live.ex", sum: "The shopper's order list, updated live when a payment lands." });
add("ctrl", "c.webhooks", "ShopWeb.StripeWebhookController", { short: "StripeWebhook", file: "lib/shop_web/controllers/stripe_webhook_controller.ex", sum: "Checks the Stripe signature, stores the event, and enqueues [[w.charge]] when a payment needs a follow-up." });
add("plug", "p.auth", "ShopWeb.Plugs.Auth", { short: "Plugs.Auth", file: "lib/shop_web/plugs/auth.ex", sum: "Loads the scope from the session and sends a guest to sign-in." });

/* core */
add("ctx", "x.orders", "Shop.Orders", { file: "lib/shop/orders.ex", sum: "Places, cancels, and refunds orders. The order status moves only through these functions.",
  steps: ["`place/2` reserves the stock and inserts the order as `pending`.", "`mark_paid/2` moves it to `paid` and enqueues [[w.receipt]].", "`cancel/2` releases the stock."], rel: ["x.stock", "x.payments"] });
add("ctx", "x.payments", "Shop.Payments", { file: "lib/shop/payments.ex", sum: "Talks to [[e.stripe]]. It classifies each payment result into an outcome.", rel: ["e.stripe"] });
add("ctx", "x.stock", "Shop.Stock", { file: "lib/shop/stock.ex", sum: "Reserves and releases items. A reservation ends after 15 minutes." });
add("ctx", "x.accounts", "Shop.Accounts", { file: "lib/shop/accounts.ex", sum: "Shoppers, staff, and their permissions." });

/* jobs: `queue`, `cron`, `badge`, `from` and `to` feed the queue maps */
const W = (id, short, queue, o) => add("worker", id, "Shop.Workers." + short, { short, queue, file: "lib/shop/workers/" + short.replace(/[A-Z]/g, (c, i) => (i ? "_" : "") + c.toLowerCase()) + ".ex", badge: o.cron ? "cron" : undefined, section: "jobs", ...o });
W("w.charge", "ChargeOrder", "billing", { sum: "Captures the payment for one order and moves it to `paid`.", facts: [["Queue", "`:billing`"], ["Attempts", "5"]], from: [["c.webhooks", "payment event"], "r.checkout"], to: [["e.stripe", "capture"]] });
W("w.receipt", "SendReceipt", "mailers", { sum: "Emails the receipt for a paid order.", to: ["e.mail"] });
W("w.expire", "ExpireCarts", "default", { cron: "*/15 * * * *", sum: "Releases stock held by carts older than 15 minutes.", to: ["x.stock"] });
W("w.report", "SalesReport", "default", { cron: "0 * * * *", sum: "Writes the hourly sales numbers." });
W("w.refund", "RefundOrder", "billing", { sum: "Sends a refund to Stripe and moves the order to `refunded`.", to: [["e.stripe", "refund"]] });

/* data */
add("store", "s.tables", "Postgres tables", { plain: true, file: "priv/repo/migrations/", sum: "orders, order_lines, payments, reservations, users, jobs." });
add("deploy", "d.release", "Release pipeline", { plain: true, file: ".github/workflows/deploy.yml", sum: "A green build on `main` runs the migrations, then replaces the containers one by one." });

/* map-only nodes */
add("queue", "q.billing", ":billing", { section: "jobs", sum: "Payment work. 2 at a time." });
add("queue", "q.mailers", ":mailers", { section: "jobs", sum: "Emails. 3 at a time." });
add("queue", "q.default", ":default", { section: "jobs", sum: "Cron sweeps and reports. 5 at a time." });

const bx = (id, node, x, y, w, h, color, kicker, label, sub) => ({ id, node, x, y, w, h, color, kicker, label, sub });

window.ATLAS = {
  meta: { title: "Acme Shop Map", subtitle: "read from the code" },
  nodes: N,
  kinds: {
    area: { label: "System area", color: "ext" }, ext: { label: "Outside system", color: "ext" }, law: { label: "Rule", color: "ext" },
    page: { label: "Page", color: "web" }, ctrl: { label: "Controller", color: "web" }, plug: { label: "Plug", color: "web" },
    ctx: { label: "Module", color: "core" }, worker: { label: "Job worker", color: "jobs" }, queue: { label: "Queue", color: "jobs" },
    store: { label: "Data store", color: "data" }, deploy: { label: "Deploy", color: "ext" },
  },
  kindSection: { area: "overview", ext: "overview", law: "overview", page: "web", ctrl: "web", plug: "web", ctx: "flows", worker: "jobs", store: "data", deploy: "data" },
  legend: { web: "Web", core: "Core", jobs: "Jobs", data: "Data", ext: "Outside" },
  words: { chain: "Job chain", starts: "enqueues", startedBy: "enqueues this" },
  chains: [["w.charge", "w.receipt", "the capture succeeds"]],
  sideSkipKinds: ["law", "queue"],

  maps: {
    root: { title: "System", w: 1000, h: 420, intro: "Hover a box to see what it is. A box with a small map in its corner opens a closer map.",
      boxes: [
        bx("users", "m.users", 20, 40, 170, 76, "ext", "people", "Shoppers and staff", "browser"),
        bx("web", "m.web", 250, 30, 220, 96, "web", "app", "Web layer", "pages, webhooks,\nplugs"),
        bx("core", "m.core", 540, 30, 220, 96, "core", "app", "Core modules", "orders, payments,\nstock, accounts"),
        bx("stripe", "e.stripe", 820, 40, 160, 76, "ext", "outside", "Stripe", "card payments"),
        bx("jobs", "m.jobs", 250, 220, 220, 86, "jobs", "app", "Background jobs", "3 queues,\n5 workers"),
        bx("db", "m.db", 540, 220, 220, 86, "data", "data", "Postgres", "orders and jobs"),
        bx("mail", "e.mail", 820, 230, 160, 76, "ext", "outside", "Postmark", "receipt emails"),
      ],
      edges: [
        { from: "users", to: "web", label: "HTTPS" }, { from: "web", to: "core", label: "calls" }, { from: "core", to: "stripe", label: "API", both: true },
        { from: "core", to: "jobs", label: "enqueue", both: true }, { from: "core", to: "db", label: "SQL" }, { from: "jobs", to: "db", label: "jobs table" },
        { from: "jobs", to: "mail", label: "send", a: [470, 290], b: [820, 290] },
      ] },
    jobs: { title: "Background jobs", node: "m.jobs", w: 1000, h: 330, intro: "Producers insert jobs. Each queue runs its workers. Click a queue to see what starts its workers.",
      zones: [{ id: "queues", x: 520, y: 16, w: 460, h: 290, label: "queues" }],
      tourIntro: "Play the steps to follow one ChargeOrder job from the insert to the queue.",
      tour: [
        { text: "[[x.orders]] inserts a ChargeOrder job in the same transaction as the order.", on: ["prod", "db"], move: ["prod>db"], sub: { db: "1 row is available" } },
        { text: "The `:billing` queue has a free slot, so it fetches the row and runs [[w.charge]].", on: ["db", "q1"], move: ["db>queues"], sub: { q1: "1 of 2 slots used" } },
        { text: "When the capture succeeds, the job enqueues [[w.receipt]] on `:mailers`.", on: ["q1", "q2"], sub: { q2: "1 of 3 slots used" } },
        { text: "On its schedule, the cron plugin inserts its jobs in the same table.", on: ["cron", "db"], move: ["cron>db"] },
      ],
      boxes: [
        bx("cron", "o.cron", 20, 30, 220, 76, "jobs", "plugin", "Cron plugin", "2 entries"),
        bx("prod", "m.core", 20, 150, 220, 76, "core", "app", "Core modules", "enqueue in the\nsame transaction"),
        bx("db", "m.db", 290, 110, 170, 76, "data", "data", "jobs table", "one row per job"),
        bx("q1", "q.billing", 540, 44, 200, 76, "jobs", "2 slots", ":billing", "ChargeOrder,\nRefundOrder"),
        bx("q2", "q.mailers", 760, 44, 200, 76, "jobs", "3 slots", ":mailers", "SendReceipt"),
        bx("q3", "q.default", 540, 150, 200, 76, "jobs", "5 slots", ":default", "ExpireCarts,\nSalesReport"),
      ],
      edges: [{ from: "cron", to: "db", label: "on schedule" }, { from: "prod", to: "db", label: "insert" }, { from: "db", to: "queues", label: "fetch" }] },
    "q.billing": { auto: "group", prop: "queue", value: "billing", title: ":billing", node: "q.billing", cronNode: "o.cron", intro: "What starts the billing workers, and what they reach.", heads: ["Started by", "Workers", "Reaches"] },
    "q.mailers": { auto: "group", prop: "queue", value: "mailers", title: ":mailers", node: "q.mailers", cronNode: "o.cron", heads: ["Started by", "Workers", "Reaches"] },
    "q.default": { auto: "group", prop: "queue", value: "default", title: ":default", node: "q.default", cronNode: "o.cron", heads: ["Started by", "Workers", "Reaches"] },
    core: { auto: "cols", title: "Core modules", node: "m.core", intro: "Who calls whom inside the core.", heads: ["Callers", "Modules", "Outside"],
      cols: [["r.checkout", "c.webhooks"], ["x.orders", "x.payments", "x.stock"], ["e.stripe", "w.receipt"]],
      edges: [["r.checkout", "x.orders", "place"], ["c.webhooks", "x.payments"], ["x.orders", "x.stock", "reserve"], ["x.orders", "x.payments"], ["x.payments", "e.stripe", "charge"], ["x.orders", "w.receipt", "enqueue"]] },
    web: { auto: "list", title: "Web layer", node: "m.web", center: ["r.checkout", "r.orders", "c.webhooks", "p.auth"], heads: ["Mentioned by", "Web modules", "Uses"] },
  },

  lanes: { ui: { label: "Browser", color: "web" }, web: { label: "Web", color: "web" }, core: { label: "Core", color: "core" }, jobs: { label: "Jobs", color: "jobs" }, ext: { label: "Outside", color: "ext" } },
  laneOrder: ["ui", "web", "core", "jobs", "ext"],

  sections: [
    { id: "overview", title: "Overview", color: "ext", heading: "How Acme Shop fits together", intro: "A shop with a checkout, card payments, and emails.",
      blocks: [
        { type: "map", title: "System map" },
        { type: "cards", title: "Rules the code keeps", ids: ["l.money"] },
      ] },
    { id: "flows", title: "Flows", color: "io", heading: "How a purchase works",
      blocks: [{ type: "tabs", tabs: [
        { id: "buy", title: "Checkout", intro: "A shopper pays for a cart.", blocks: [{ type: "lanes", steps: [
          { lane: "ui", title: "Press Pay", from: null, text: "The shopper presses Pay on the checkout page.", node: "r.checkout" },
          { lane: "web", title: "pay event", msg: "LiveView event", text: "`CheckoutLive` checks the cart again and calls [[x.orders]].", node: "r.checkout" },
          { lane: "core", title: "Reserve stock", msg: "place/2", text: "`place/2` reserves the stock and inserts a `pending` order.", node: "x.orders", mods: ["x.stock"] },
          { lane: "ext", title: "Charge card", msg: "API", text: "[[x.payments]] asks Stripe to authorise the card.", node: "e.stripe" },
          { lane: "web", title: "Webhook", from: "ext", msg: "payment event", text: "Stripe calls the webhook when the payment settles.", node: "c.webhooks" },
          { lane: "jobs", title: "ChargeOrder", msg: "enqueue", text: "The capture runs in a job, so a retry is safe.", node: "w.charge" },
          { lane: "jobs", title: "SendReceipt", text: "A paid order enqueues the receipt email.", node: "w.receipt" },
        ] }] },
        { id: "states", title: "States", intro: "Click a state or an arrow.", blocks: [{ type: "states", machines: [
          { id: "order", title: "An order: orders.status", wide: true, w: 760, h: 200, intro: "The status changes only in `Shop.Orders`.", start: [40, 100, "pending"],
            states: [
              { id: "pending", x: 90, y: 78, w: 130, h: 44, desc: "Stock is reserved. The card is not captured yet.", mods: ["x.stock"] },
              { id: "paid", x: 330, y: 78, w: 120, h: 44, desc: "The capture succeeded.", mods: ["w.charge"] },
              { id: "refunded", x: 590, y: 30, w: 140, h: 44, term: true, desc: "Money went back to the card.", mods: ["w.refund"] },
              { id: "cancelled", x: 590, y: 126, w: 140, h: 44, term: true, desc: "The stock went back." },
            ],
            trans: [
              { from: "start", to: "pending", label: "", text: "`Orders.place/2` inserts the order.", mods: ["x.orders"] },
              { from: "pending", to: "paid", label: "mark_paid", text: "[[w.charge]] captures the payment and calls `mark_paid/2`.", mods: ["w.charge"] },
              { from: "paid", to: "refunded", label: "refund", text: "Staff refund the order; [[w.refund]] calls Stripe.", mods: ["w.refund"] },
              { from: "pending", to: "cancelled", label: "cancel", ctrl: [400, 190], text: "[[w.expire]] or the shopper cancels. The stock goes back.", mods: ["w.expire"] },
            ] },
        ] }] },
        { id: "outcomes", title: "Payment outcomes", intro: "What `Payments.classify/1` does with each Stripe result.", blocks: [{ type: "flow", panel: "Payment outcomes", heads: ["Stripe result", "Reaction", "Result"],
          modes: [["live", "Live mode"], ["test", "Test mode"]], modeNotes: { test: "In test mode no email is sent." }, mods: ["x.payments"],
          rows: [
            { id: "f1", label: "succeeded", sub: "", path: [["f1", "m1"], ["m1", "z1"], ["m1", "z2", "live"]], text: "The order is paid and the receipt is sent." },
            { id: "f2", label: "requires_action", sub: "3-D Secure", path: [["f2", "m2"], ["m2", "z3"]], text: "The shopper confirms in the bank's page, and the page tries again." },
            { id: "f3", label: "card_declined", sub: "", path: [["f3", "m3"], ["m3", "z4"]], text: "The order stays pending and shows the decline." },
            { id: "f4", label: "card_declined", sub: "fraudulent", path: [["f4", "m3"], ["m3", "z4"], ["f4", "m4"], ["m4", "z5"]], text: "The decline also flags the account for staff." },
          ],
          mid: [
            { id: "m1", label: "mark_paid", sub: "order to paid", file: "lib/shop/orders.ex", text: "Moves the order to `paid` and enqueues the receipt." },
            { id: "m2", label: "ask_again", sub: "show the bank page", text: "Sends the shopper to confirm the payment." },
            { id: "m3", label: "keep_pending", sub: "no change", text: "Leaves the order as it is." },
            { id: "m4", label: "flag_account", sub: "staff review", text: "Adds a flag for staff to review." },
          ],
          end: [
            { id: "z1", label: "Order paid", color: "core" }, { id: "z2", label: "Receipt emailed", color: "jobs" },
            { id: "z3", label: "Shopper confirms", color: "web" }, { id: "z4", label: "Decline shown", color: "proc" }, { id: "z5", label: "Staff review", color: "ext" },
          ] }] },
        { id: "checks", title: "Checkout checks", intro: "The checks `pay` runs before it charges, in order. The first one that fails stops the flow.", blocks: [{ type: "chain", panel: "Checkout checks",
          start: "The shopper presses Pay", end: "All pass: charge the card", endText: "The order is placed and the card is charged.", endMods: ["x.orders"], whenPrefix: "stops when",
          toggles: [{ id: "who", options: [["guest", "Guest"], ["member", "Member"]] }],
          steps: [
            { id: "k1", name: "CartNotEmpty", when: "the cart is empty", result: { r1: "Show the empty cart", r2: "no order" }, text: "A cart can be empty after another tab checked out." },
            { id: "k2", name: "StockHeld", when: "a reservation ended", result: { r1: "Reserve again", r2: "15 minutes more" }, text: "[[w.expire]] ends reservations after 15 minutes.", mods: ["x.stock"] },
            { id: "k3", name: "SignedIn", when: "the shopper is a guest", result: { r1: "Ask for an email", r2: "guest checkout" }, alt: [{ if: { who: "member" }, r1: "Skip", r2: "members are signed in", note: "A member passes this check." }], text: "Guests can buy with an email address." },
          ] }] },
      ] }] },
    { id: "jobs", title: "Jobs", color: "jobs", heading: "Background jobs",
      blocks: [
        { type: "groups", title: "Queues and workers", groups: [
          { label: ":billing", slots: 2, about: "Payment work.", where: { queue: "billing" } },
          { label: ":mailers", slots: 3, about: "Emails.", where: { queue: "mailers" } },
          { label: ":default", slots: 5, about: "Sweeps and reports.", where: { queue: "default" } },
        ] },
        { type: "timeline", title: "Cron: one hour", sub: "Each tick is one start.", rows: [{ expr: "*/15 * * * *", period: 15, node: "w.expire" }, { expr: "0 * * * *", period: 60, node: "w.report" }] },
        { type: "flows", title: "Job chains", flows: [{ title: "A payment", chain: ["c.webhooks", { w: "payment event" }, "w.charge", { w: "captured" }, "w.receipt"] }] },
      ] },
    { id: "web", title: "Web", color: "web", heading: "Web layer",
      blocks: [
        { type: "path", title: "A request", hops: [{ label: ":browser", text: "session, CSRF", node: "p.auth" }, { label: "Auth", text: "sign-in or redirect", node: "p.auth" }, { label: "LiveView", text: "mount, events", node: "r.checkout" }] },
        { type: "table", title: "Routes", cols: ["Route", "Module", "What it is for"], rows: [
          { cells: ["live /checkout", "CheckoutLive", "pay for the cart"], node: "r.checkout" },
          { cells: ["live /orders", "OrdersLive", "the shopper's orders"], node: "r.orders" },
          { cells: ["POST /webhooks/stripe", "StripeWebhook", "payment events"], node: "c.webhooks" },
        ] },
      ] },
    { id: "data", title: "Data", color: "data", heading: "Data and deploy",
      blocks: [
        { type: "grid", blocks: [
          { type: "cards", title: "Stores", ids: ["s.tables", "m.db"] },
          { type: "notes", title: "Good to know", items: ["Jobs and orders share one database, so a job commits with its order."] },
        ] },
        { type: "tree", title: "Start-up order", items: [{ name: "Repo", node: "m.db" }, { name: "Jobs", node: "m.jobs", desc: "after the repo" }, { name: "Endpoint", node: "m.web", desc: "last" }] },
        { type: "cards", title: "Deploy", kind: "deploy" },
      ] },
  ],
};
})();
