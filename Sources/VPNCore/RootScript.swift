import Foundation

/// Generates the two bash programs that run as root.
///
/// Both are passed to `bash -c` as text; root never reads a script from disk. Nothing that
/// came from the VPN server is interpolated into them: the cookie, fingerprint, resolve entry
/// and URL arrive as lines on the FIFO and are only ever used as quoted variables.
///
/// The interpolated values are compile-time constants in production (tests override them).
public struct RootScript: Sendable {
    public var runDirectory: String
    public var allowedExecutables: [String]
    /// Exit status 0 means "an openconnect is already running".
    public var runningCheck: [String]
    /// The connect URL's host must be this domain or a subdomain of it.
    public var allowedDomain: String
    /// Extra openconnect options. Only used by the integration test.
    public var extraArguments: [String]
    public var openTimeout: Int
    public var cookieTimeout: Int
    public var killAfter: Int
    /// Code signing requirement the openconnect shipped inside the app must satisfy.
    public var helperRequirement: String
    /// SHA-256 of the vpnc-script shipped inside the app (Resources/vpnc-script).
    public var vpncScriptSHA256: String

    public static let releaseHelperRequirement = #"anchor apple generic and identifier "io.github.mammut001.uottawavpn.openconnect" and certificate leaf[subject.OU] = "Z5D5N7CU6L""#
    public static let bundledVpncScriptSHA256 = "f0c4d936a382f07711263242699b5e2d85d1ace37136bb78785d352997c17742"

    public init(runDirectory: String, allowedExecutables: [String], runningCheck: [String],
                allowedDomain: String, extraArguments: [String] = [],
                openTimeout: Int = 30, cookieTimeout: Int = 600, killAfter: Int = 30,
                helperRequirement: String = RootScript.releaseHelperRequirement,
                vpncScriptSHA256: String = RootScript.bundledVpncScriptSHA256) {
        self.helperRequirement = helperRequirement
        self.vpncScriptSHA256 = vpncScriptSHA256
        self.runDirectory = runDirectory
        self.allowedExecutables = allowedExecutables
        self.runningCheck = runningCheck
        self.allowedDomain = allowedDomain
        self.extraArguments = extraArguments
        self.openTimeout = openTimeout
        self.cookieTimeout = cookieTimeout
        self.killAfter = killAfter
    }

    public static let production = RootScript(
        runDirectory: "/var/run/io.github.mammut001.uottawavpn",
        allowedExecutables: OpenConnect.candidatePaths,
        runningCheck: ["/usr/bin/pgrep", "-x", "openconnect"],
        allowedDomain: "uottawa.ca"
    )

    public var logPath: String { runDirectory + "/session.log" }

    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var preamble: String {
        """
        set -u
        umask 022
        PATH=/usr/bin:/bin:/usr/sbin:/sbin
        LC_ALL=C
        TZ=UTC
        export PATH LC_ALL TZ
        unset PERL5LIB PERL5OPT PERLLIB PERL5DB
        """
    }

    private var executableCase: String {
        // An empty list still has to be a valid case pattern; '' matches no real path.
        allowedExecutables.isEmpty ? "''" : allowedExecutables.map(Self.shellQuote).joined(separator: "|")
    }

    /// Foreground part, run by `do shell script`. Arguments: fifo, openconnect path, supervisor text.
    /// Prints OK and returns at once, leaving the supervisor running in the background.
    public var launcher: String {
        """
        \(preamble)
        fifo=$1
        oc=$2
        supervisor=$3
        dir=\(Self.shellQuote(runDirectory))
        log=\(Self.shellQuote(logPath))
        fail() { printf 'ERROR %s\\n' "$1"; exit 0; }
        bundled=
        case "$oc" in
          \(executableCase)) ;;
          /*/Contents/Helpers/openconnect) bundled=1 ;;
          *) fail 'unexpected openconnect path' ;;
        esac
        [ -x "$oc" ] || fail 'openconnect is not executable'
        [ -p "$fifo" ] && [ ! -L "$fifo" ] || fail 'control pipe is missing'
        if \(runningCheck.map(Self.shellQuote).joined(separator: " ")) >/dev/null 2>&1; then
          printf 'ALREADY_RUNNING\\n'
          exit 0
        fi
        [ ! -L "$dir" ] || fail 'run directory is a symlink'
        mkdir -p "$dir" || fail 'cannot create run directory'
        [ -d "$dir" ] && [ -O "$dir" ] || fail 'run directory has the wrong owner'
        chmod 755 "$dir" || fail 'cannot set run directory mode'
        # The app bundle is writable by the user, so what is in it is never run as root
        # directly. Copy first, into a directory only root can touch, then check the copies.
        script=
        bin="$dir/bin"
        rm -rf "$bin"
        if [ -n "$bundled" ]; then
          vpnc=${oc%/Helpers/openconnect}/Resources/vpnc-script
          [ -f "$oc" ] && [ ! -L "$oc" ] || fail 'bundled openconnect is not a regular file'
          [ -f "$vpnc" ] && [ ! -L "$vpnc" ] || fail 'bundled vpnc-script is not a regular file'
          ( umask 077; mkdir "$bin" ) || fail 'cannot create helper directory'
          cp "$oc" "$bin/openconnect" && cp "$vpnc" "$bin/vpnc-script" || fail 'cannot copy bundled helper'
          if ! codesign --verify --strict --test-requirement \(Self.shellQuote("=" + helperRequirement)) "$bin/openconnect" >/dev/null 2>&1; then
            rm -rf "$bin"
            fail 'bundled openconnect failed its signature check'
          fi
          sum=$(shasum -a 256 < "$bin/vpnc-script")
          if [ "${sum%% *}" != \(Self.shellQuote(vpncScriptSHA256)) ]; then
            rm -rf "$bin"
            fail 'bundled vpnc-script has been modified'
          fi
          chmod 755 "$bin" "$bin/openconnect" "$bin/vpnc-script" || fail 'cannot set helper mode'
          oc="$bin/openconnect"
          script="$bin/vpnc-script"
        fi
        rm -f "$log"
        ( set -C; : > "$log" ) || fail 'cannot create log'
        # Two things about how `do shell script ... with administrator privileges` starts us:
        # SIGTERM is ignored. That is inherited, and bash cannot undo a signal that was ignored
        # when it started, so reset dispositions and the mask: the supervisor stops its
        # children with SIGTERM.
        # And we belong to the authorization service, which launchd idle-exits after about two
        # minutes, killing its process group. setsid takes the tunnel out of it.
        /usr/bin/perl -e 'use POSIX ();
          POSIX::setsid() != -1 or die "setsid: $!";
          POSIX::sigprocmask(POSIX::SIG_SETMASK(), POSIX::SigSet->new()) or die "sigprocmask: $!";
          $SIG{$_} = "DEFAULT" for qw(HUP INT QUIT PIPE ALRM TERM CHLD);
          exec { $ARGV[0] } @ARGV;
          die "exec: $!";' \\
          /bin/bash -p -c "$supervisor" uottawa-vpn-supervisor "$fifo" "$oc" "$script" </dev/null >>"$log" 2>&1 &
        printf 'OK\\n'
        """
    }

    /// Background part. Arguments: fifo, openconnect path, vpnc-script path (empty for
    /// openconnect's own default). stdout/stderr are the log.
    ///
    /// The app holds the only write end of the FIFO for as long as the tunnel should live.
    /// A line or EOF on it (Disconnect, Quit, crash, SIGKILL of the app) stops openconnect
    /// with SIGTERM, which makes it log off and run vpnc-script's disconnect phase.
    public var supervisor: String {
        let extra = extraArguments.map(Self.shellQuote).joined(separator: " ")
        return """
        \(preamble)
        fifo=$1
        oc=$2
        script=${3:-}
        trap '' HUP
        die() {
          printf '__UOVPN_ERROR__ %s\\n' "$1"
          printf '__UOVPN_EXIT__ 1\\n'
          exit 1
        }
        case "$oc" in
          \(executableCase)|\(Self.shellQuote(runDirectory + "/bin/openconnect"))) ;;
          *) die 'unexpected openconnect path' ;;
        esac

        # Opening a FIFO blocks until the app opens the other end. Give up if it never does.
        ( sleep \(openTimeout); printf '__UOVPN_ERROR__ app never opened the control pipe\\n__UOVPN_EXIT__ 1\\n'; kill -KILL $$ ) &
        watchdog=$!
        exec 3< "$fifo"
        kill "$watchdog" 2>/dev/null
        wait "$watchdog" 2>/dev/null

        cookie= fingerprint= resolve= url=
        # Approval comes first and sign-in second, so this wait includes typing the MFA code.
        IFS= read -r -t \(cookieTimeout) cookie <&3 || die 'incomplete request'
        [ "$cookie" != stop ] || die 'cancelled before connecting'
        IFS= read -r -t 10 fingerprint <&3 || die 'incomplete request'
        IFS= read -r -t 10 resolve <&3 || die 'incomplete request'
        IFS= read -r -t 10 url <&3 || die 'incomplete request'

        [ -n "$cookie" ] || die 'empty cookie'
        case "$fingerprint" in
          pin-sha256:?*|sha256:?*|sha1:?*) ;;
          *) die 'invalid server fingerprint' ;;
        esac
        case "${fingerprint#*:}" in
          *[!A-Za-z0-9+/=]*) die 'invalid server fingerprint' ;;
        esac
        if [ -n "$resolve" ]; then
          case "$resolve" in
            -*|*[!A-Za-z0-9.:-]*) die 'invalid resolve entry' ;;
            ?*:?*) ;;
            *) die 'invalid resolve entry' ;;
          esac
        fi
        case "$url" in
          *[!A-Za-z0-9._~:/?=\\&%+-]*) die 'invalid connect URL' ;;
          https://?*) ;;
          *) die 'invalid connect URL' ;;
        esac
        host=${url#https://}
        host=${host%%/*}
        host=${host%%\\?*}
        host=${host%%:*}
        domain=\(Self.shellQuote(allowedDomain))
        case "$host" in
          "$domain"|*."$domain") ;;
          *) die 'connect URL is outside the allowed domain' ;;
        esac

        args=(--protocol=anyconnect --cookie-on-stdin --non-inter --servercert "$fingerprint")
        [ -z "$resolve" ] || args=("${args[@]}" --resolve "$resolve")
        [ -z "$script" ] || args=("${args[@]}" --script "$script")
        args=("${args[@]}" \(extra) "$url")

        # printf is a builtin: the cookie goes through a pipe, never through argv or the environment.
        printf '%s\\n' "$cookie" | "$oc" "${args[@]}" 3<&- &
        child=$!
        unset cookie
        printf '__UOVPN_PID__ %s\\n' "$child"
        trap 'kill -TERM "$child" 2>/dev/null' TERM INT

        (
          trap - TERM INT
          IFS= read -r _ <&3
          kill -TERM "$child" 2>/dev/null || exit 0
          n=0
          while [ "$n" -lt \(killAfter) ]; do
            sleep 1
            kill -0 "$child" 2>/dev/null || exit 0
            n=$((n + 1))
          done
          printf '__UOVPN_ERROR__ openconnect did not stop in time and was killed\\n'
          kill -KILL "$child" 2>/dev/null
        ) &
        watcher=$!
        exec 3<&-

        while :; do
          wait "$child"
          status=$?
          kill -0 "$child" 2>/dev/null || break
        done
        kill "$watcher" 2>/dev/null
        printf '__UOVPN_EXIT__ %s\\n' "$status"
        """
    }
}
