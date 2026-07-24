# adopt-fixture

A small **existing** Node project (a `slugify` helper) used to test shipyard's
`/adopt` skill: onboarding a repo that already ships, without touching its code.

- `npm run lint` — syntax check
- `npm test` — node:test unit tests
- `npm run build` — copy `src` → `dist`

Adopt should add the shipyard layer + gates + board as a **reviewable PR**,
keeping this CI (`ci`) and `src/index.js` unchanged.
