// The offline TLS-pin regression test drives the internal chain-acceptance
// decision directly with generated certificates (tests/TlsPinTest).
using System.Runtime.CompilerServices;

[assembly: InternalsVisibleTo("TlsPinTest")]
[assembly: InternalsVisibleTo("AuthSecurityTest")]
[assembly: InternalsVisibleTo("SessionSettingsTest")]
[assembly: InternalsVisibleTo("LiveFixes292")]
[assembly: InternalsVisibleTo("LiveFixes982")]
[assembly: InternalsVisibleTo("LiveFixes1036")]
[assembly: InternalsVisibleTo("LiveFixes1015")]
[assembly: InternalsVisibleTo("LiveB1")]
