package smartwire

// this is the version of the smartwire Go driver
const smartwire_client_version = "Release 12.0.5.0"

// SmartVersion identifies the Smart Associates internal fork build. The
// wire-level smartwire_client_version above is deliberately unchanged (the server
// parses it and requires the "Release X.Y" form; upstream itself still says
// 12.0.5.0 at tag v12.0.12). The base segment tracks the true fork point:
// IBM/nzgo master 8c25d58 = tag v12.0.12. Keep it reconciled with
// `git merge-base HEAD ibm/master` on every rebase. See README-SMART.md.
const SmartVersion = "12.0.12+smart.10"
