# ACG Pluralsight two-step sign-in fix

Pluralsight now asks for an email, then a password. The previous ACG auto-login matched neither the new `email-address` field nor its page-wide first “Sign in” button safely, so it could fail before authentication or select the A Cloud Guru banner.

The v0.5.14 fix adds the new email selector arms, scopes submit to the field's form (with a filtered fallback for formless pages), handles one-step, two-step, and password-only starts, and waits for navigation or MFA after password submission. A missing password step is reported as `password_step_unavailable` without a screenshot. Offline mocked-page and browser fixture coverage is in `scripts/lib/acg/tests/providers/pluralsight_login.test.js` and `scripts/lib/acg/tests/pluralsight-login.spec.js`.

The full spec (capture, root cause, Acceptance, reviews) lives in k3d-manager: `docs/bugs/2026-11-30-acg-login-two-step-identifier-first-form.md`, with parent `docs/bugs/2026-11-11-acg-auto-login-fails-without-recording-which-page-it-saw.md`.
