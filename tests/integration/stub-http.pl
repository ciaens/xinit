#!/usr/bin/perl
# A receiver of webhooks for the notification scenarios: it keeps each request it is given, and
# answers with a fixed status. It needs nothing but perl, and speaks no TLS.
#
# Usage: stub-http.pl <port> <directory> [<status>]
#   <directory>/request-N.head   the Nth request: its first line, then its headers
#   <directory>/request-N.body   what it carried
# The status is 200 unless another one is given.
use strict;
use warnings;
use IO::Socket::INET;

my ($port, $dir, $status) = @ARGV;
$status ||= 200;
umask 077;
my $server = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1', LocalPort => $port, Listen => 5, ReuseAddr => 1
) or die "cannot listen on $port: $!\n";
$SIG{TERM} = sub { exit 0 };
my $count = 0;

sub keep {
    my ($file, $content) = @_;
    open(my $out, '>', "$dir/$file.part") or die "cannot write in $dir: $!\n";
    binmode $out;
    print $out $content;
    close $out;
    # Whole, or not there: a test may be waiting for it.
    rename "$dir/$file.part", "$dir/$file";
}

while (my $client = $server->accept) {
    my ($head, $length, $expect, $body) = ('', 0, 0, '');
    while (my $line = <$client>) {
        $line =~ s/\r?\n$//;
        last if $line eq '';
        $head .= "$line\n";
        $length = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
        $expect = 1 if $line =~ /^Expect:\s*100-continue/i;
    }
    print $client "HTTP/1.1 100 Continue\r\n\r\n" if $expect;
    while (length($body) < $length) {
        my $read = read($client, my $chunk, $length - length($body));
        last unless $read;
        $body .= $chunk;
    }
    if ($head ne '') {
        $count++;
        keep("request-$count.body", $body);
        keep("request-$count.head", $head);
    }
    print $client "HTTP/1.1 $status xinit-test\r\nContent-Type: text/plain\r\n",
        "Content-Length: 2\r\nConnection: close\r\n\r\nok";
    close $client;
}
