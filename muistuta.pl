use strict;
use IO::Socket;
use Fcntl;
use Irssi;
use POSIX;
use Time::Piece;
use Data::Dumper;
use DBI;
use lib Irssi::get_irssi_dir() . '/scripts/irssi-scripts';	# LAama1 2024-07-26
use KaaosRadioClass;

use vars qw($VERSION %IRSSI);

$VERSION = '2.04';
%IRSSI = (
	authors     => 'LAama1',
	contact     => 'LAama1@ircnet',
	name        => 'muistuta.pl',
	description => 'provides an interface to irssi via unix sockets',
	license     => 'GPLv2',
	url         => 'https://kaaos.radio',
	changed     => '2026-10-25',
);
my $help = "Käytä: !muistuta <aika> <viesti>, missä aika on esim. 10s, 5min, 2h, 3pv, 1kk. Esim: !muistuta 10min Käy hakemassa maito. !muistutukset, listaa kaikki muistutukset. !muistuta poista 1 (anna numero mikä sinun muistutuksistasi poistetaan)";
my $socket_file = "/tmp/irssi_muistuta.sock";
my $add_cron_script = "add_cron.sh";
my $DEBUG = 1;
my $timers = {};
my $window_name = 'muistuta';
my $counter = 0;
my $database_file = Irssi::get_irssi_dir() . '/scripts/muistuta.sqlite';

unless (-e $database_file) {
	unless(open BINFILE, $database_file) {
		prindw("Unable to create database file: $database_file");
		die;
	}
	close BINFILE;
	CREATE_DB();
	prind("Database file created.");
} else {
	prind("Database file found!");
}

sub CREATE_DB {
	my $sql = q{
		CREATE TABLE IF NOT EXISTS timers (
			nick TEXT NOT NULL,
			timer_id TEXT NOT NULL,
			server TEXT NOT NULL,
			target TEXT NOT NULL,
			note TEXT NOT NULL,
			value TEXT NOT NULL,
			unit TEXT NOT NULL,
			added INTEGER NOT NULL,
			kind TEXT NOT NULL CHECK (kind IN ('irssi', 'at', 'cron')),
			PRIMARY KEY (nick, timer_id)
		)
	};
	KaaosRadioClass::writeToDB($database_file, $sql);
	return;
}

# delete old socket file if exists
unlink $socket_file;
# create the socket
my $my_socket = IO::Socket::UNIX->new(Local  => $socket_file,
								   Type   => SOCK_STREAM,
								   Listen => 2) or 
								   die "Cannot create Unix socket: $@";

chmod 0700, $socket_file;
# set this socket as nonblocking so we can check stuff without interrupting irssi.
nonblock($my_socket);

sub save_timer {
	my ($nick, $index) = @_;
	my $timer = $timers->{$nick}->{$index};

	KaaosRadioClass::insertSQL($database_file, q{
		INSERT OR REPLACE INTO timers
		(nick, timer_id, server, target, note, value, unit, added, kind)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
	}, $nick, $index, @{$timer}{qw(server target note value unit added kind)});
}

sub timer_deadline {
	my ($timer) = @_;
	my %seconds = (seconds => 1, minutes => 60, hours => 3600, days => 86400);
	die "Unsupported timer unit: $timer->{unit}" unless exists $seconds{$timer->{unit}};
	return $timer->{added} + $timer->{value} * $seconds{$timer->{unit}};
}

sub schedule_timer {
	my ($nick, $index) = @_;
	my $timer = $timers->{$nick}->{$index};
	my $delay = (timer_deadline($timer) - time) * 1000;
	$delay = 1 if $delay < 1;
	$timer->{tag} = Irssi::timeout_add_once($delay, \&timer_func,
		join(', ', $timer->{server}, $timer->{target}, $nick, $index, $timer->{note}));
}

sub create_timer {
	my ($server, $target, $nick, $value, $unit, $note) = @_;
	my $index = $counter++;
	$timers->{$nick}->{$index} = {
		server => $server->{tag},
		target => $target,
		nick => $nick,
		note => $note,
		value => $value,
		unit => $unit,
		added => time,
		kind => 'irssi',
	};
	save_timer($nick, $index);
	schedule_timer($nick, $index);
}

sub load_reminders {
	my $dbh = KaaosRadioClass::connectSqlite($database_file);
	my $rows = $dbh->selectall_arrayref('SELECT * FROM timers', { Slice => {} });
	foreach my $timer (@{$rows}) {
		my $nick = $timer->{nick};
		my $index = delete $timer->{timer_id};
		if ($index =~ /(\d+)$/ && $1 >= $counter) {
			$counter = $1 + 1;
		}
		if ($timer->{kind} ne 'cron' && timer_deadline($timer) <= time) {
			KaaosRadioClass::insertSQL($database_file, q{
				DELETE FROM timers WHERE nick = ? AND timer_id = ?
			}, $nick, $index);
			printa("Discarded expired reminder: $nick, $index");
			next;
		}
		$timers->{$nick}->{$index} = $timer;
		if ($timer->{kind} eq 'irssi') {
			schedule_timer($nick, $index);
		} else {
			# External jobs already survive script reloads; restore only their metadata.
			$timer->{tag} = $timer->{kind} eq 'at' ? $index : 'cronjob_' . $index;
		}
	}
	$dbh->disconnect();
}

sub get_reminders_from_db {
	my $dbh = KaaosRadioClass::connectSqlite($database_file);
	my $rows = $dbh->selectall_arrayref('SELECT * FROM timers', { Slice => {} });
	$dbh->disconnect();
	return $rows;
}


# method to set a socket handle as nonblocking
sub nonblock {
	my($fd) = @_;
	my $flags = fcntl($fd, F_GETFL, 0);
	fcntl($fd, F_SETFL, $flags | O_NONBLOCK);
}

# check the socket for data and act upon it
sub check_sock {
	my $msg;
	if (-S $socket_file) {
	} else {
		prindw("Socket file does not exist.");
	}
	if (my $client = $my_socket->accept()) {
		printa("Accepted client connection on socket.");
		$client->recv($msg, 1024);
		printa("Received message from client: $msg");
		if ($msg =~ /^([^,]+),\s*(.*?)\s*$/) {
			my $nick = $1;
			my $timertag = $2;
			unless (exists $timers->{$nick}->{$timertag}) {
				prindw("Unknown reminder from socket: $nick, $timertag");
				return;
			}
			my $timer = $timers->{$nick}->{$timertag};
			my $servertag = $timer->{server};
			my $target = $timer->{target};
			printa("Got message from socket: servertag: $servertag, target: $target");
			msg_to_channel($servertag, $target, $nick, $timer->{note});
			remove_timer($nick, $timertag);
		}
	}
}

sub msg_to_channel {
	my ($tag, $target, $nick, $note, @rest) = @_;
	#dp("i here.. tag: $tag, target: $target, nick: $nick, note: $note");

	my @windows = Irssi::windows();
	foreach my $window (@windows) {

		next if $window->{name} eq '(status)';
		next unless defined $window->{active}->{type} && $window->{active}->{type} eq 'CHANNEL';

		if($window->{active}->{name} eq $target && $window->{active_server}->{tag} eq $tag) {
			dp("Found! $window->{active}->{name}");
			$window->{active_server}->command("msg $window->{active}->{name} $nick, muistathan.. $note");
		}
	}
	return;
}

# parse bad characters that might trigger linux commands when using "at"
sub parse_bad {
	my ($word, @test) = @_;
	$word =~ s/\./ /g;	# .	with space
	#$word =~ s/\s.*//;  # multiple spaces
	$word =~ s/"//g;	# "
	$word =~ s/\///g;	# /
	$word =~ s/\|//g;	# |
	$word =~ s/\$//g;	# $
	return $word;
}

sub event_pubmsg {
	my ($server, $msg, $nick, $address, $target) = @_;
	return if $nick eq $server->{nick};		# self test
	return unless $msg =~ /^!muistut/ || $msg =~ /^\?muistut/;

	my ($sec,$min,$hour,$mday,$mon,$year,$wday, $yday, $isdst) = localtime(time);
	my ($unit, $value, $note);

	if ($msg =~ /^!muistuta ([1-9])\s?(?:h|t|hours|hour|tuntia|tunti) ?(.*)$/) {
		# 1-9 hours. Use persistent Irssi timers.
		$unit = 'hours';
		$value = $1;
		$note = $2;

		create_timer($server, $target, $nick, $value, $unit, $note);
		$server->command("msg -channel $target ööh juu koitan muistaa muistuttaa.. (${value}h)");
	} elsif ($msg =~ /^!muistuta (\d+)\s?(?:sek|seconds|s) ?(.*)$/) {
		# some seconds
		$unit = 'seconds';
		$value = $1;
		$note = $2;
		create_timer($server, $target, $nick, $value, $unit, $note);
		$server->command("msg -channel $target juubajuu koitan muistaa muistuttaa.. (${value}s)");
	} elsif ($msg =~ /^!muistuta (\d+)\s?(?:h|t|hours|tuntia) ?(.*)$/) {
		# 10+ hours. create at-command job.
		$unit = 'hours';
		$value = $1;
		$note = $2;
		create_at_command($server, $target, $nick, $value, $unit, $note);
		chomp(my $at_time = `date --date="$value $unit" +"%Y-%m-%d %H:%M"`);

		$server->command("msg -channel $target jeh juu koitan muistaa muistuttaa.. (${value}h, $at_time)");
	} elsif ($msg =~ /^!muistuta (\d+)\s?(?:kk|months|mo) ?(.*)$/) {
		# months
		$unit = 'months';
		$value = $1;
		$note = $2;
		chomp(my $cron_minute = `date --date="$value $unit" +"%M"`);
		chomp(my $cron_hour = `date --date="$value $unit" +"%H"`);
		chomp(my $cron_day = `date --date="$value $unit" +"%d"`);
		chomp(my $cron_month = `date --date="$value $unit" +"%m"`);
		chomp(my $cron_year = `date --date="$value $unit" +"%Y"`);
		printa("cron_minute: $cron_minute, cron_hour: $cron_hour, cron_day: $cron_day, cron_month: $cron_month, cron_year: $cron_year");
		my $target_time = "$cron_year-$cron_month-$cron_day $cron_hour:$cron_minute";
		$note = parse_bad($note);
		create_cronjob($server, $target, $nick, "$cron_minute", $cron_hour, $cron_day, $cron_month, $note);
		$server->command("msg -channel $target öh juu koitan muistaa muistuttaa.. Tallensinkohan.. (${value}kk, $target_time)");
	} elsif ($msg =~ /^!muistuta (\d+)\s?(?:pv|days|d|päivää|päivä|p) ?(.*)$/) {
		# days
		$unit = 'days';
		$value = $1;
		$note = $2;

		chomp(my $cron_minute = `date --date="$value $unit" +"%M"`);
		chomp(my $cron_hour = `date --date="$value $unit" +"%H"`);
		chomp(my $cron_day = `date --date="$value $unit" +"%d"`);
		chomp(my $cron_month = `date --date="$value $unit" +"%m"`);
		chomp(my $cron_year = `date --date="$value $unit" +"%Y"`);
		printa("cron_minute: $cron_minute, cron_hour: $cron_hour, cron_day: $cron_day, cron_month: $cron_month, cron_year: $cron_year");
		my $target_time = "$cron_year-$cron_month-$cron_day $cron_hour:$cron_minute";
		$note = parse_bad($note);
		create_cronjob($server, $target, $nick, $cron_minute, $cron_hour, $cron_day, $cron_month, $note);

		$server->command("msg -channel $target ööh juu koitan muistaa muistuttaa.. Tallensinkohan... (${value}pv, $target_time)");
	} elsif ($msg =~ /^!muistuta (\d+)\s?(?:min|minutes|mins|minute|m) ?(.*)$/ ) {
		# minutes
		prind("$msg from: $target, $nick");
		$unit = 'minutes';
		$value = $1;
		$note = $2;
		$note = parse_bad($note);
		create_at_command($server, $target, $nick, $value, $unit, $note);
		create_timer($server, $target, $nick, $value, $unit, $note);
		$server->command("msg -channel $target ööh juu koitan muistaa muistuttaa.. (${value}m)");
	}
	
	elsif ($msg =~ /^!muistutukset/) {
		my $count = scalar(keys(%{$timers->{$nick}}));
		print_muistutukset_from_atq();
		if ($count == 0) {
			$server->command("msg -channel $target Sinulla ei ole muistutuksia.");
			return;
		}
		foreach my $data (keys(%{$timers->{$nick}})) {
			my $when_str = get_when_string($nick, $data);
			my $newdata = $data;
			$newdata =~ s/^at_command_//;
			$server->command("msg -channel $target Muistutus #$newdata: " . 
				$timers->{$nick}->{$data}->{'value'} . ' ' . $timers->{$nick}->{$data}->{'unit'} . 
				#", lisätty: " . strftime("%Y-%m-%d %H:%M:%S", localtime($timers->{$nick}->{$data}->{'added'})) . 
				", hälytys: $when_str, viesti: " . $timers->{$nick}->{$data}->{'note'});
		}
	}

	elsif ($msg =~ /^!(?:muistuta|muistutus) (?:poista|del|delete) (\d+|at_command_\d+)/) {
		my $index = $1;
		if (remove_timer($nick, $index)) {
			$server->command("msg -channel $target Muistutus poistettu: $index");
		} else {
			$server->command("msg -channel $target Muistutusta ei löytynyt: $index");
		}
	}

	else {
		# print help
		$server->command("msg -channel $target $help");

	}
	return;
}

sub timer_func {
	my ($data, @rest) = @_;
	if ($data =~ /(.*?), (.*?), (.*?), (.*?), (.*?)$/) {
		my $servertag = $1;
		my $target = $2;
		my $nick = $3;
		my $counter = $4;
		my $note = $5;
		printa("Timer completed: Server tag: $servertag, Target: $target, nick: $nick, counter: $counter, note: $note");
		msg_to_channel($servertag, $target, $nick, $note);
		remove_timer($nick, $counter);
	}
}

# remove a timer from a nick
sub remove_timer {
	my ($nick, $index, @rest) = @_;
	printa("Removing timer for nick: $nick, index: $index");
	if (exists $timers->{$nick}->{$index}) {
		KaaosRadioClass::insertSQL($database_file, q{
			DELETE FROM timers WHERE nick = ? AND timer_id = ?
		}, $nick, $index);
		if ($timers->{$nick}->{$index}->{kind} eq 'irssi') {
			Irssi::timeout_remove($timers->{$nick}->{$index}->{'tag'});
		}
		delete $timers->{$nick}->{$index};
		printa("Muistutus poistettu: $nick, index: $index");
		return 1;
	} else {
		printa("Ei muistutusta nimellä: $nick, index: $index");
		return 0;
	}
}

sub create_at_command {
	my ($server, $target, $nick, $value, $unit, $note, @rest) = @_;
	my $time = $value . ' ' . $unit;
	my $servertag = $server->{tag};
	my $timertag = 'at_command_' . $counter++;
	my $command = 'echo "echo \"' . $nick . ',' . $timertag . '\" | nc -U ' . $socket_file . ' | at now +'.$time . '" 2>/dev/null';
	create_window($window_name);
	chomp(my $retval = `$command`);

	printa("At-command created: ".$command.", retval: ". $retval);
	$timers->{$nick}->{$timertag} = {
		'server' => $servertag,
		'target' => $target,
		'nick' => $nick,
		'tag' => $timertag,
		'note' => $note,
		'value' => $value,
		'unit' => $unit,
		'added' => time,
		'kind' => 'at',
	};
	save_timer($nick, $timertag);
}

sub create_cronjob {
	my ($server, $target, $nick, $min, $hour, $dom, $mo, $note, @rest) = @_;
	my $index = $counter++;
	my $command = 'echo "'.$nick.', '.$index.'" | nc -U '.$socket_file;
	#create_window($window_name);
	printa("Command: " . $command);
	my $commandline = '/home/laama/.irssi/scripts/irssi-scripts/add_cron.sh '.$min.' '.$hour.' '.$dom.' '.$mo.' * '. $command;
	printa("Commandline: ".$commandline);
	Irssi::command("exec -name create_cronjob -interactive $commandline");

	$timers->{$nick}->{$index} =  {
		'server' => $server->{tag},
		'target' => $target,
		'nick' => $nick,
		'tag' => 'cronjob_' . $index,
		'note' => $note,
		'value' => "$min $hour $dom $mo *",
		'unit' => 'cronjob',
		'added' => time,
		'kind' => 'cron',
	};
	save_timer($nick, $index);
}



sub print_muistutukset_from_atq {
	my ($data, @rest) = @_;

	chomp(my @rvalues = `atq 2>/dev/null`);
	if (@rvalues) {
		printa("AT queue has " . scalar(@rvalues) . " jobs:");
	}
	foreach my $value (@rvalues) {
		printa("value: $value");
		$value =~ s/\t/ /g;
		$value =~ /^(\d+) (\w{3}) (\w{3}) (\d{1,2}) (\d{2}:\d{2}:\d{2}) (20\d{2}) (\w) (\w+)/;
		my $pid = $1;
		my $weekday = $2;
		my $month = $3;
		my $day = $4;
		my $time = $5;
		my $year = $6;
		my $queue = $7;
		my $owner = $8;
		$value =~ s/^(\d+) //;
		$value =~ s/ a \w*$//;
		printa(__LINE__ . " AT-command, pid: $pid, owner: $owner, time_str: " . $value . ", strptime format: %a %b %d %H:%M:%S %Y");
		my $timepiece = Time::Piece->strptime($value, "%a %b %d %H:%M:%S %Y");
		my $unixtime = $timepiece->epoch;
		my $hourminutes = $timepiece->strftime("%H:%M");
		#printa(__LINE__ . " parsed time: " . $timepiece->strftime("%Y-%m-%d %H:%M:%S") . ", unixtime: $unixtime, gmtime: " . gmtime->epoch . ', hourminutes: ' . $hourminutes);
		my $in = $unixtime - gmtime->epoch;
		#printa(__LINE__ . ": unixtime: $unixtime, now: " . time . ", in: $in seconds, " . $in / 60 . " minutes, " . $in / 3600 . " hours, " . $in / 86400 . " days");
		my $in_str = $in < 60
			? $in . ' seconds'
			: $in < 3600
				? sprintf("%.1f minutes (%.0f min)", $in/60, $in/60)
			: $in < 86400
				? sprintf("%.2f hours (%.0f h)", $in/3600, $in/3600)
			: sprintf("%.2f days (%.0f d)", $in/86400, $in/86400);

		printa("Muistutus (at): pid: $pid, time: $time, date: $day $month $year ($weekday) queue: $queue, owner: $owner, in: $in_str");

	}
	foreach my $user (keys(%{$timers})) {
		foreach my $key (keys(%{$timers->{$user}})) {
			my $when_str = get_when_string($user, $key);
			$key =~ s/^at_command_//;

			printa(__LINE__ . " $user muistutus #$key: " . $timers->{$user}->{$key}->{'note'} .
				", added: " . strftime("%Y-%m-%d %H:%M:%S", localtime($timers->{$user}->{$key}->{'added'})) . 
				", when: " . $when_str .
				", value: " . $timers->{$user}->{$key}->{'value'} . ' ' . $timers->{$user}->{$key}->{'unit'} .
				', note: ' . $timers->{$user}->{$key}->{'note'});
		}

	}
}

sub print_muistutukset_info() {
	my ($data, @rest) = @_;

	prind("Version: $VERSION");
	prind("SQLite timer storage: $database_file (saved on creation, loaded on startup; expired timers discarded)");
	prind("Socket file for communicating with Irssi from crontab and AT jobs: $socket_file");
	# check if socket file exists and is readable
	if (-e $socket_file && -r $socket_file) {
		prind("Socket file exists and is readable.");
	} else {
		prind("Socket file does not exist or is not readable.");
	}
}


sub get_when_string {
	my ($user, $index, @rest) = @_;
	my $when = $timers->{$user}->{$index}->{'added'} + ($timers->{$user}->{$index}->{'value'} * 
	   ($timers->{$user}->{$index}->{'unit'} eq 'seconds' ? 1 :
		$timers->{$user}->{$index}->{'unit'} eq 'minutes' ? 60 :
		$timers->{$user}->{$index}->{'unit'} eq 'hours'   ? 3600 :
		$timers->{$user}->{$index}->{'unit'} eq 'days'    ? 86400 :
		0));
	my $when_str = strftime("%Y-%m-%d %H:%M:%S", localtime($when));
	return $when_str;
}

sub create_window {
    my ($window_name) = @_;
    my $window = Irssi::window_find_name($window_name);
    unless ($window) {
        prind("Create new window: $window_name");
        Irssi::command("window new hidden");
        Irssi::command("window name $window_name");
    }
    Irssi::command("window goto $window_name");
}

# print debug messages
sub prind {
	my ($msg, @rest) = @_;
	print("%G".$IRSSI{name}.">%n " . $msg);
}

# print warning messages
sub prindw {
	my ($text, @rest) = @_;
	printa("\0034" . $IRSSI{name} . " warning>\003 " . $text);
}

# print to active window
sub printa {
	my ($msg, @rest) = @_;
	create_window($window_name);
	Irssi::active_win()->print("%G".$IRSSI{name}.">%n " . $msg);
}

sub dp {
	return unless $DEBUG == 1;
	create_window($window_name);
	Irssi::active_win()->print("%R".$IRSSI{name}." debug >%n @_");
	return;
}

sub da {
	return unless $DEBUG == 1;
	create_window($window_name);
	Irssi::active_win()->print("%R".$IRSSI{name}." debug>%n ");
	Irssi::active_win()->print(Dumper(@_));
	return;
}

load_reminders();
my $timer_socket = Irssi::timeout_add(500, \&check_sock, []);

Irssi::signal_add('message public', 'event_pubmsg');
Irssi::command_bind('muistutukset', 'print_muistutukset_from_atq', 'muistuta');
Irssi::command_bind('muistutukset_info', 'print_muistutukset_info', 'muistuta');
#Irssi::signal_add('message private', 'event_privmsg');
prind("v$VERSION loaded.");

__END__

=head1 TIMER STORAGE

Requires DBI and DBD::SQLite. Reminders are saved immediately to
scripts/muistuta.sqlite under the Irssi configuration directory. SQLite
errors are raised rather than acknowledging a reminder as successfully saved.
Completed and deleted reminders are removed from the database.

On script load, pending Irssi timers resume with their original deadlines.
Expired timers are discarded. Runtime timeout handles are never persisted.
Existing at/cron jobs are not recreated; only their reminder metadata is
restored. These jobs still require the external scheduling tools and the
script's Unix socket to deliver notifications.

=cut
