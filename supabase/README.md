# Supabase schema and authorization

The migration in `migrations/` is the source of truth for the documented
`profiles`, `surplus`, and `demand` data model. Anonymous clients have no table
or function access. Providers and requesters can manage only their own rows;
administrators can manage all rows. `match_resources` is the sole controlled
cross-owner read path and requires ownership of its source listing.

Attachments use the private `resource-attachments` bucket and must be stored
under a caller-owned path, such as `<user-id>/receipt.pdf`.

Run the database checks with the Supabase CLI:

```sh
supabase db reset
supabase test db
```

The pgTAP test covers anonymous, owner, cross-tenant, and administrator access
for each public table, storage objects, and the matchmaking function.
