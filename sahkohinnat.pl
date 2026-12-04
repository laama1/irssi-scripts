use Irssi;
use vars qw($VERSION %IRSSI);
use strict;
use warnings;
use utf8;
use open ':std', ':encoding(UTF-8)';  # Terminal expects UTF-8
use POSIX;
use Data::Dumper;
use DBI;
use JSON;
use DateTime;
use Time::HiRes;
use HTTP::Headers;
use LWP::UserAgent;
use lib Irssi::get_irssi_dir() . '/scripts/irssi-scripts';
use KaaosRadioClass;
use DateTime::Format::ISO8601;

$VERSION = '0.1';
my $DEBUG = 1;
%IRSSI = (
	authors => 'LAama1',
	contact => 'LAama1@ircnet',
	name => 'sahkohinnat',
	description => 'Sähkön hinnat',
	license => 'BSD',
	url => 'http://www.kaaosradio.fi',
	changed => '2026-11-12',
);


my $alv = 1.0;  # porssisahko.net will return price with tax included
my $marginal = 2.93; # tax snt / kwh

my $porssisahako_net_url = 'https://api.porssisahko.net/v2/latest-prices.json';   # dates are UTC, prices are with tax included

my $pricedata = {};
my $database_file = Irssi::get_irssi_dir() . '/scripts/porssisahko_net.sqlite';


unless (-e $database_file) {
	unless(open FILE, '>'.$database_file) {
		prindw("Unable to create database file: $database_file");
		die;
	}
	close FILE;
	create_db();
	prindd("Database file $database_file created.");
} else {
	prindd("Database file $database_file found!");
}

sub create_porssisahko_net_url {
    return $porssisahako_net_url;
}

sub get_help {
	return '!sähkö tulostaa sähkön hinnan. https://bot.8-b.fi/#s1"';
}

sub pub_msg {
	my ($serverrec, $msg, $nick, $address, $target) = @_;
    my $mynick = quotemeta $serverrec->{nick};
	return if ($nick eq $mynick);   #self-test

    $msg = Encode::decode('UTF-8', $msg);
	if ($msg =~ /^\?s[aä]hk[oö]/sgi) {
		#if(floodCheck() > 0) {
        #    $serverrec->command("MSG $target $nick: <flood>");
        #    return;
        #}
		my $help = get_help();
		$serverrec->command("MSG $target $help");
	} elsif ($msg =~ /^\!s[aä]hk[oö]$/sgi) {
		if(floodCheck() > 0) {
            $serverrec->command("MSG $target $nick: <flood>");
            prindd("Flood detected for $nick on channel $target");
            return;
        }
        my $msg = do_sahkonhinta();
		prindd("!sähkö request from $nick on channel $target");
        msg_channel($serverrec, $target, $msg);
    }
}

sub create_db {
    my $sqlquery = q{
        CREATE TABLE IF NOT EXISTS prices (
            start_utc INTEGER PRIMARY KEY,
            end_utc INTEGER NOT NULL,
            price REAL NOT NULL
        )
    };
    KaaosRadioClass::writeToDB($database_file, $sqlquery);
}

sub save_price_data_to_db {
    my ($prices) = @_;
    my $dbh = connectSqlite($database_file);
    my $saved = eval {
        my $insert = $dbh->prepare("INSERT or ignore INTO prices (start_utc, end_utc, price) VALUES (?, ?, ?)");
        foreach my $data (@$prices) {
            my $start = DateTime::Format::ISO8601->parse_datetime($data->{startDate})->epoch;
            my $end = DateTime::Format::ISO8601->parse_datetime($data->{endDate})->epoch;
            $insert->execute($start, $end, $data->{price});
        }
        $dbh->commit();
        1;
    };
    unless ($saved) {
        my $error = $@ || 'Unknown error saving price data';
        $dbh->rollback();
        $dbh->disconnect();
        die "Failed to save price data: $error";
    }
    $dbh->disconnect();
}

sub get_current_price_data_from_db {
    #my $dbh = connectSqlite($database_file);

    my $current_hour_utc = DateTime->now(time_zone => 'UTC')->strftime('%Y-%m-%dT%H');
    my $sqlquery = q{
        SELECT start_utc, end_utc, price FROM prices where start_utc >= ? ORDER BY start_utc ASC
    };
    my $result = bindSQL($database_file, $sqlquery, [$current_hour_utc]);
    #my $sth = $dbh->prepare($sqlquery);
    #my $rval = $sth->execute($current_hour_utc);
    #my $result = $sth->fetchall_arrayref({});
    #closeDB($dbh);
    prindd(__LINE__ . " Fetched current price data from database, results: " . Dumper($result)) if $DEBUG;
    return $result;
}


sub do_sahkonhinta {
    #prindd(__LINE__ . ": Fetching price data from " . $porssisahako_net_url) if $DEBUG;
    
    my $timestamp_now = DateTime->now(time_zone => 'Europe/Helsinki');
    $timestamp_now = $timestamp_now->strftime('%Y-%m-%dT%H');

    my $timestamp_1hour = DateTime->now(time_zone => 'Europe/Helsinki');
    my $duration = DateTime::Duration->new(hours => 1); # 1 hour duration
    $timestamp_1hour += $duration;
    $timestamp_1hour = $timestamp_1hour->strftime('%Y-%m-%dT%H');

	my $timestamp_2hour = DateTime->now(time_zone => 'Europe/Helsinki');
	$timestamp_2hour += ($duration + $duration);
	$timestamp_2hour = $timestamp_2hour->strftime('%Y-%m-%dT%H');

    # check local data first
    if (defined($pricedata->{$timestamp_now}) && defined($pricedata->{$timestamp_1hour}) && defined($pricedata->{$timestamp_2hour}) ) {
        prindd(__LINE__ . ": Using saved price data..") if $DEBUG;
    } else {
        # check database data
        my $oldPriceData = get_current_price_data_from_db();
        if (defined $oldPriceData && scalar $oldPriceData > 1) {
            prindd(__LINE__ . ": Using current data from database") if $DEBUG;
            print Dumper($oldPriceData);
            $pricedata = $oldPriceData;
        } else {
            prindd(__LINE__ . ": No old price data found, fetching new data...") if $DEBUG;
            $pricedata = fetch_porssisahko_net_data();
        }
    }
    return print_price_data($pricedata, $timestamp_now, $timestamp_1hour, $timestamp_2hour);;
}

sub fetch_porssisahko_net_data {
    # porssisahako.net will returrn data for every 15 minutes in UTC timeformat

    my $json_data = '-1';
    prindd(__LINE__ . ": Fetching Porssisahko data from URL: $porssisahako_net_url") if $DEBUG;
    my $h = HTTP::Headers->new;
    $h->header('User-Agent' => 'curl/8.15.0');
    $json_data = getJSON($porssisahako_net_url, $h);
    if ($json_data ne '-1' and $json_data ne '-2' and $json_data ne '-3') {
        save_price_data_to_db($json_data->{prices});
        my @sorted_data = sort {
            $a->{price} <=> $b->{price}
        } @{$json_data->{prices}};
        $pricedata->{'cheapest_price'} = $sorted_data[0]->{price};
        $pricedata->{'cheapest_timestamp'} = convert_utc_to_local_timestamp($sorted_data[0]->{startDate});
        $pricedata->{'most_expensive_price'} = $sorted_data[-1]->{price};
        $pricedata->{'most_expensive_timestamp'} = convert_utc_to_local_timestamp($sorted_data[-1]->{startDate});
        foreach my $data (@sorted_data) {
            my $timestamp = convert_utc_to_local_timestamp($data->{startDate});
            my $price = $data->{price};
            $pricedata->{$timestamp} = $price;
        }
        my $averages = calculate_hourly_averages_from_pricedata($pricedata);
        $pricedata->{'hourly_averages'} = $averages;
        return $pricedata;
    } else {
        prindd("Could not get Pörssisähkö data..");
    }
    return undef;
}

sub convert_utc_to_local_timestamp {
    my ($utc_timestamp) = @_;
    my $dt = DateTime::Format::ISO8601->parse_datetime($utc_timestamp);
    $dt->set_time_zone('Europe/Helsinki');
    return $dt->iso8601();
}

sub calculate_hourly_averages_from_pricedata {
    # calculate hourly averages from 15 minute interval data
    my ($pricedata) = @_;
    my %hourly_averages;
    foreach my $timestamp (keys %$pricedata) {
        next if $timestamp eq 'cheapest_price' or $timestamp eq 'cheapest_timestamp' or $timestamp eq 'most_expensive_price' or $timestamp eq 'most_expensive_timestamp';
        my ($hour) = $timestamp =~ /^(\d{4}-\d{2}-\d{2}T\d{2}):/;
        push @{$hourly_averages{$hour}}, $pricedata->{$timestamp};
    }
    foreach my $hour (keys %hourly_averages) {
        my $sum = 0;
        my $count = 0;
        foreach my $price (@{$hourly_averages{$hour}}) {
            $sum += $price;
            $count++;
        }
        $hourly_averages{$hour} = $count ? $sum / $count : 0;
    }
    # sort by timestamp
    #%hourly_averages = map { $_ => $hourly_averages{$_} } sort keys %hourly_averages;

    return \%hourly_averages;
}

sub print_price_data {
    my ($pricedata, $time1, $time2, $time3) = @_;
    my $msg = 'Pörssisähkön hintatietoa ei saatu.';
    my $timenow_dt = DateTime->now(time_zone => 'Europe/Helsinki');
    my $timenow = $timenow_dt->strftime('%H:00');

    if (not ref($pricedata) || not ref $pricedata->{'cheapest_price'}) {
        prindd(__LINE__ . ": No price data available") if $DEBUG;
        return;
    }

    my $cheapest_price = $pricedata->{'cheapest_price'} // "";
    my $cheapest_time = $pricedata->{'cheapest_timestamp'} // "";
    
    my $most_expensive_price = $pricedata->{'most_expensive_price'} // "";
    my $most_expensive_time = $pricedata->{'most_expensive_timestamp'} // "";

    prindd(__LINE__ . " data: " . Dumper($pricedata));
    prindd(__LINE__ . " fg: most expensive price: " . Dumper($most_expensive_price)) if $DEBUG;


    if (defined $pricedata->{'hourly_averages'}->{$time1}) {
        my $price1 = sprintf("%.2f", $pricedata->{'hourly_averages'}->{$time1}*$alv);
        $msg = "\002Pörssisähkön hinta (Alv 25,5%, 1h ka.) (klo. $timenow):\002 " . $price1 . 'c/kWh';
    }
    if (defined $pricedata->{'hourly_averages'}->{$time2}) {
        my $price2 = sprintf("%.2f", $pricedata->{'hourly_averages'}->{$time2}*$alv);
        $msg .= ", \002+1h:\002 " . $price2 . 'c/kWh';
    }
	if (defined $pricedata->{'hourly_averages'}->{$time3}) {
		my $price3 = sprintf("%.2f", $pricedata->{'hourly_averages'}->{$time3}*$alv);
		$msg .= ", \002+2h:\002 " . $price3 . 'c/kWh';
    }
    if (defined $cheapest_price) {
        my $cheapest = sprintf("%.2f", $cheapest_price*$alv);
        my $cheapest_hour = $cheapest_time =~ /T(\d{2}):/ ? $1 : '';
        $msg .= ", \002Halvin (klo. $cheapest_hour):\002 " . $cheapest . 'c/kWh';
    }
    if (defined $most_expensive_price) {
        my $most_expensive = sprintf("%.2f", $most_expensive_price*$alv);
        my $most_expensive_hour = $most_expensive_time =~ /T(\d{2}):/ ? $1 : '';
        $msg .= ", \002Kallein (klo. $most_expensive_hour):\002 " . $most_expensive . 'c/kWh';
    }
    prindd(__LINE__ . ": Final message: " . $msg) if $DEBUG;
    return $msg;
}

sub msg_channel {
    my ($server, $target, $text, @rest) = @_;
    $text && $server->command("MSG $target $text");
}

sub prind {
    my ($text, @test) = @_;
    print("\0032" . $IRSSI{name} . ">\003 ". $text);
}

sub prindd {
	my ($text, @test) = @_;
    create_window('sahko');
	Irssi::active_win()->print("\0039" . $IRSSI{name} . ">\003 ". $text);
}
sub prindw {
	my ($text, @test) = @_;
    create_window('sahko');
	Irssi::active_win()->print("\0034" . $IRSSI{name} . " warning>\003 ". $text);
}

sub create_window {
    my ($window_name) = @_;
    my $window = Irssi::window_find_name($window_name);
    unless ($window) {
        #prind("Create new window: $window_name");
        Irssi::command("window new hidden");
        Irssi::command("window name $window_name");
        Irssi::active_win()->print("Created new window: $window_name");
    }
    Irssi::command("window goto $window_name");
}

prind('Public commands:');
prind('!sähkö tai !sahko - Pörssisähkön hinta');


prind("$IRSSI{name} $VERSION loaded.");
Irssi::signal_add_last('message public', 'pub_msg');
