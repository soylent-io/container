# Claude Code (soylent-io fork)

- Workflow simplify step: `/simplify`. Review step: `/code-review medium --max-findings 32`. Run both on `socktainer` and on each upstream PR branch before pushing.
- Build with SwiftPM (`swift build -c debug --build-tests`), then `swift test --skip-build --skip TestCLI --skip IntegrationTests`. CLI integration tests (`make integration-only`) run on the Mac.
