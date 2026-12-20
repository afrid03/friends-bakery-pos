# Friend's Bakery POS

A responsive point-of-sale and billing starter for Friend's Bakery.

## Current starter

- Responsive sales dashboard and mobile navigation
- Product catalogue and cart
- Cash, UPI, card and credit payment recording, including split entries
- Customer list and sales history
- Printable invoices and CSV/JSON export
- Shop details and invoice appearance settings

## Run locally

Open `index.html` in a modern browser, or run a local server:

```bash
python -m http.server 8000
```

Then visit http://localhost:8000.

## Important current limitations

This initial website package is still a browser-only prototype. It stores records in the current browser's local storage. It is **not yet connected to Supabase**, and it does not yet provide cloud sync, owner login in the website, or verified UPI payments. The Supabase project and database tables were configured separately in the Supabase dashboard. The next development step is to add Supabase authentication and replace local-only storage with secure database operations protected by Row Level Security.

The displayed UPI QR area is a demo placeholder. It does not collect or verify payments. Card payments are recorded manually; no card details are collected.

## GitHub

Repository intended for this project: `afrid03/friends-bakery-pos`.

Do not commit `.env` files, passwords, Supabase secret keys, or service-role keys. A browser app should use only the Supabase publishable key, with correctly configured RLS policies.
