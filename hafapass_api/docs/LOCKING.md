# Lock order documentation

## Partner stats links (p1.15)

Create, reveal, rotate, and revoke acquire locks in this order:

1. `organizations` — `FOR NO KEY UPDATE`
2. `events` — `FOR NO KEY UPDATE`
3. `promoters` — row lock
4. `partner_stats_links` — row lock (rotate/revoke lock the active row)

Permission `:view_finance` is rechecked under the organization and event locks
before any mutation.
