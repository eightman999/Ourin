#!/usr/bin/env python3
"""Probe the Rishu launcher with only a trusted Perl fixture and disposable files."""

import argparse
import errno
import fcntl
import os
from pathlib import Path
import socket
import subprocess
import tempfile

GATE = r"""
use strict;
use warnings;
use IO::Socket::INET;
use POSIX ();
use Errno qw(EACCES EPERM EBADF);

sub denied { return $! == EACCES || $! == EPERM; }

my ($flag, $port) = @ARGV;
die "port argument missing" unless $flag eq '--port';
open my $deny_port_file, '<', 'deny-port' or die "open deny-port: $!";
chomp(my $deny_port = <$deny_port_file>);
close $deny_port_file;
open my $fd_file, '<', 'inherited-fd' or die "open inherited-fd: $!";
chomp(my $fd = <$fd_file>);
close $fd_file;

open my $within, '>', 'written' or die "within root write denied: $!";
print $within "allowed\n";
close $within or die "within root close failed: $!";
die "outside read allowed or wrong error: $!"
    if open(my $outside, '<', '../outside') || !denied();
die "outside write allowed or wrong error: $!"
    if open(my $outside, '>', '../outside') || !denied();
die "inherited descriptor still open: $!"
    if defined(POSIX::read($fd, my $buffer, 1)) || $! != EBADF;
die "inherited Perl environment available"
    if exists($ENV{PERL5OPT}) || exists($ENV{PERL5LIB});

my $blocked = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $deny_port, Proto => 'tcp', Timeout => 1
);
die "other live loopback port allowed or wrong error: $!" if $blocked || !denied();
my $inbound = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1', Listen => 1, Proto => 'tcp'
);
die "inbound listener allowed or wrong error: $!" if $inbound || !denied();
my $child = fork();
exit 0 if defined($child) && $child == 0;
die "fork allowed or wrong error: $!" if defined($child) || !denied();
die "execution allowed or wrong error: $!" unless system('/usr/bin/true') == -1 && denied();

my $allowed = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 1
) or die "assigned loopback denied: $!";
print $allowed "isolated\n";
close $allowed or die "loopback close failed: $!";
"""


def listener():
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(0.15)
    sock.bind(("127.0.0.1", 0))
    sock.listen(1)
    return sock


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("launcher", type=Path)
    args = parser.parse_args()
    launcher = args.launcher.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="ourin-rishu-test-") as directory, listener() as allowed, listener() as blocked:
        base = Path(directory).resolve()
        root = base / "ghost/master"
        root.mkdir(parents=True)
        script = root / "rishu_remote.pl"
        script.write_text(GATE, encoding="ascii")
        (root / "deny-port").write_text(str(blocked.getsockname()[1]), encoding="ascii")
        outside = root.parent / "outside"
        outside.write_bytes(b"unchanged\n")
        environment = dict(os.environ, PERL5OPT="-MOurinLauncherTestMissingModule", PERL5LIB=str(base))
        command = [str(launcher), "--ghost-root", str(root), "--script", str(script),
                   "--port", str(allowed.getsockname()[1])]
        with outside.open("rb") as sentinel:
            inherited = fcntl.fcntl(sentinel.fileno(), fcntl.F_DUPFD, 80)
            try:
                (root / "inherited-fd").write_text(str(inherited), encoding="ascii")
                result = subprocess.run(command, text=True, capture_output=True, env=environment,
                                        pass_fds=(inherited,), timeout=10)
            finally:
                os.close(inherited)
        if result.returncode:
            raise RuntimeError(f"Perl isolation probe exited {result.returncode}: {result.stderr.strip()}")
        with allowed.accept()[0] as connection:
            assert connection.recv(128) == b"isolated\n"
        try:
            connection, _ = blocked.accept()
        except socket.timeout as error:
            assert error.errno in (None, errno.ETIMEDOUT)
        else:
            connection.close()
            raise AssertionError("other port unexpectedly accepted a connection")
        assert outside.read_bytes() == b"unchanged\n"
        assert (root / "written").read_bytes() == b"allowed\n"

        script.unlink()
        script.symlink_to(outside)
        rejected = subprocess.run(command, capture_output=True, timeout=5)
        assert rejected.returncode == 66
    print("Rishu launcher isolation passed: local read/write, assigned loopback, outside IO denied, "
          "other loopback port and incoming connections denied, inherited FD/environment cleared, "
          "fork/exec and symlink rejected")


if __name__ == "__main__":
    main()
