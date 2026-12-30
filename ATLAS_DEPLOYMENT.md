# Surf API production deployment

The mini programs use https://surf.soda.fan/api/v1. The Atlas primary hostname is
`surf-shared-api.sola.day`. Preserve the custom domain binding for `surf.soda.fan`.

Use the `integration/surf-backend` branch and the default Atlas CLI profile at
`https://atlas.sola.day`. Verify the local ignored `.atlas/link.json` points to
project `homepod-surf-shared`, instance `si_4f3c5854-3694-45fc-a906-8253a6b05952`
on target `homepod-apps`. The juluo profile and Ginger configs refer to other services.

From the repository root, check `atlas status --json` and compare the active
deployment ID with the X-Atlas-Deployment header on the public health endpoint.
Record the previous image and verify a fresh, private database backup before
applying migrations. Keep runtime variables in Atlas. Do not import an old env file.

Run `atlas up --config atlas.json` from the clean pushed checkout. The Rails
entrypoint runs db:prepare unless DEPLOYMENT_WARMUP is true. For blue-green
deployments check compatibility with the previous version before switching traffic.

Verify the deployment ID and HTTP 200 on /up and /api/v1/cities at surf.soda.fan.
Check migration versions and the affected API responses. The version path
/.well-known/atlas/version may return 404. If rollback is needed, check schema
compatibility before routing back to the previous deployment.
