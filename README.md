# Friend's Bakery POS

A responsive, online-first point-of-sale app for Friend's Bakery. It uses Supabase
Authentication and Postgres for cloud data, with owner, manager, and cashier
roles. GST is calculated on top of listed prices and can be enabled for new
bills from shop settings.

## Run locally

Open `index.html` in a browser, or serve the repository root:

```bash
python3 -m http.server 8000
```

Visit <http://localhost:8000>. Sign-in requires an existing Supabase Auth
account and a bakery membership for staff accounts.

## Supabase setup

The browser app uses the project's public Supabase URL and publishable key.
Never put a Supabase secret or service-role key in this repository or browser
code. Keep Row Level Security enabled.

The migrations are in `supabase/migrations/`. For a fresh deployment or a
database restore, apply them in this order:

1. Back up the database and review
   `202612300001_pos_workflows.sql`. It adds POS fields, audit tables, and
   transactional RPCs without changing historic bills.
2. Apply migration 001, then deploy the updated website. The website requires
   these RPCs and fields.
3. After the updated website is live and verified, review and apply
   `202612300002_enforce_pos_workflow_permissions.sql`. It removes direct
   browser writes to bills, payments, and stock so those workflows must use
   the authorized RPCs.
4. Apply `202612300003_customer_loyalty_points.sql` to award one point for
   every ₹100 actually collected. Udhar earns points as payments arrive;
   spend below ₹100 carries forward between purchases. Historical payments
   are not backfilled.
5. Apply `202612300004_product_images.sql` before deploying the product image
   controls. It adds the product image path and a public Supabase Storage
   bucket; only bakery owners and managers can upload or remove images.
6. Apply `202612300005_customer_catalog_and_credit_rules.sql` before deploying
   the customer details, logo, and public catalogue UI. It adds a protected
   sale RPC that requires a named customer, valid phone number, and address
   whenever a bill has an unpaid balance. The public catalogue RPC returns only
   shop branding and active product/variant names and prices.
7. Deploy and verify the updated website, then apply
   `202612300006_revoke_legacy_sale_rpc.sql`. This removes the old sale RPC so
   authenticated clients cannot bypass the Udhar customer-details checks.
8. Apply `202701020007_product_variant_permissions.sql` to allow only owners
   and managers to add or edit variants for their active products, while all
   bakery roles can read their variants.
9. Apply `202701020008_customer_profile_edit_permissions.sql` to let
   authenticated owners and managers update only customer name, phone,
   address, and loyalty points.
10. Apply `202701020009_customer_loyalty_redemption.sql` before deploying the
    loyalty redemption controls. It records redeemed points on new bills and
    atomically deducts them from the matching customer account. One point
    reduces the final bill total by ₹1; redemption does not earn points.

Do not apply migrations 002 or 006 before deploying a client that uses the
replacement RPCs. The no-login catalogue deliberately excludes customer
records, Udhar balances, loyalty points, and stock. WhatsApp actions only open
message drafts for staff review; no messages are sent automatically.
Test the migrations and role permissions on a non-production project first.
User accounts and Owner/Manager/Cashier memberships must be provisioned in
Supabase; the website does not create staff accounts.

Product images can be JPG, PNG, or WebP up to 5 MB. They are public product
assets, so anyone with an image URL can view them. The shop logo uses the same
public asset bucket and format/size limits.

## Vercel

The app is a static website; it has no build step or server-side secrets.
Import `afrid03/friends-bakery-pos` into Vercel, choose the **Other** framework
preset, leave the build command empty, and use `.` as the output directory.
The repository's root `index.html` is the entry point. Connect the Vercel
project to the `main` branch to enable automatic deployments after pushes.
The public product catalogue is available at
<https://www.friendsbakery.tech/catalog>.

## Operational notes

- Bills, payments, inventory movements, and price overrides are recorded in
  Supabase. Cashiers can bill, reprint bills, and collect Udhar; only the Owner
  and Manager can manage products, stock, discounts, reports, and settings.
- UPI QR codes are for customer-initiated payments only. Staff must verify
  payment independently; the app does not process or verify payments.
- Udhar reminders open a prefilled WhatsApp message for staff to review and
  send manually. Automated messaging is not enabled.
- Download regular backups from the settings page and retain secure database
  backups as well.

## GitHub

Repository: `afrid03/friends-bakery-pos`.

Do not commit passwords, `.env` files, Supabase secret keys, or service-role
keys. The publishable key used by a browser app is not a substitute for secure
Row Level Security policies.
