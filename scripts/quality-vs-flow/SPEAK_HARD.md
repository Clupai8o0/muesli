# Hard-terms set: read into the mic

Run `./scripts/quality-vs-flow/run.sh rec` from the repo root. It shows each line and records it; you read all 24 three times (normal, fast, slow).
Say the spoken symbols as written ("dash dash", "dot env"). Say the "um", "no wait" and "scratch that" parts. Don't fix slips; keep going.
Quit any time with `q`; running it again picks up where you stopped.


## tech

1. We should run kubectl rollout restart on the ingress controller, then check the Prometheus alerts in Grafana.
2. The Postgres query planner skipped the GIN index, so the JSONB lookup fell back to a sequential scan.
3. Our RAG pipeline chunks the PDFs, embeds them with a sentence transformer, and stores the vectors in pgvector.
4. The WebSocket handshake fails behind Cloudflare because the Nginx proxy strips the Upgrade header.
5. Validate the tRPC input with Zod, then cache the response in Redis with a sixty second TTL.
6. The CoreML encoder runs on the Neural Engine, but the MLX decoder still falls back to the GPU on Ventura.

## code

7. Wrap the search input in use debounced value and pass the result to use query.
8. Run git rebase dash dash onto main, then git push dash dash force with lease.
9. The config lives in dot env dot local, under the key next public API URL.
10. Set max tokens to four thousand ninety six and temperature to zero point two.

## numbers

11. The p ninety nine latency went from four hundred milliseconds to one point two seconds after the deploy.
12. Ship version two point fourteen point three to TestFlight by Friday at five thirty PM.
13. We need SOC two and HIPAA sign off before the GDPR review, ideally by Q one.

## names

14. Ask Oluwaseun Adeyemi and Nguyen Thi Hoa to review the pull request.
15. Saoirse and Tadhg are presenting first, then Xiaoming Zhou closes the session.
16. Send the invoice to Bartholomew Szczepanski at Kowalczyk Logistics.

## self-correction

17. Deploy to staging at three, no wait, four PM, and ping the on call channel.
18. Bump the Terraform provider to version five, scratch that, version six.
19. Store the tokens in Redis, actually no, in the Keychain, since they are long lived.
20. Um, so the, uh, the Kafka consumer is, like, lagging by about two million messages.

## list

21. Before the release we need to do three things. One, rotate the AWS access keys. Two, bump the OpenSSL dependency. Three, rerun the Playwright end to end tests.
22. Agenda for the sprint review: first the Kafka consumer lag, second the Terraform drift, third the flaky Jest snapshots.
23. Stack for the new service: TypeScript, Fastify, Prisma, Postgres, and BullMQ.
24. Bugs to fix today. Number one, the OAuth callback loops. Number two, the CSV export drops UTF eight characters. Number three, the iOS widget shows stale data.
