# URL shortener

`https://s.polpetta.online` uses the existing public wildcard DNS, nginx and
TLS certificate. Anyone can follow a short link. To create, edit or delete
links, sign in from the tailnet through tsidp. Links are owned by the OIDC
`sub` claim, not by email or display name. App sessions last 12 hours.
When creating a link, choose a custom short path such as `my-link` or leave
it blank to generate a random one. Custom paths must be unique across users.

## Before deploying serverone

1. From the tailnet, open `https://idp.polpetta.online` as a tsidp admin and
   register a confidential client named `url-shortener` with the exact
   redirect URI `https://s.polpetta.online/callback`.
2. In the fleet secrets repo's `serverone.yaml`, put the generated ID and
   secret at `url-shortener/oauth-client-id` and
   `url-shortener/oauth-client-secret`, respectively. Update the flake's
   `secrets-repo` input to the revision containing them before deploying.
3. Deploy `serverone` as usual. The VPS already forwards HTTPS to its nginx,
   so this service does not need a new edge forward.

## Verify after deploying

- `curl -i https://s.polpetta.online/healthz` should return `204`.
- From the tailnet, sign in and create a link. Open the resulting short URL
  from a device outside the tailnet, then reload the dashboard to see its
  click count. Check that editing the destination keeps the short URL and
  deleting the link makes it return `404`.

SQLite lives at `/mnt/SSD/apps/url-shortener/shortener.sqlite`. Include the
volume in backups. Counts record GET redirects, including bots and previews,
not unique people. No visitor information is stored in SQLite.
