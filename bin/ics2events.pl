#!/usr/bin/env perl
use strict;
use warnings;
use 5.010;

use Data::ICal               ();
use DateTime                 ();
use DateTime::Format::ICal   ();
use DateTime::Format::W3CDTF ();
use Encode                   qw(encode decode);
use Getopt::Long             qw(GetOptions);
use JSON                     qw(to_json);
use LWP::UserAgent           ();

my @DEFAULT_FEEDS = (
	{
		ics =>
			'https://calendar.google.com/calendar/ical/63nbat07agq7lmlrqbren3o2h8%40group.calendar.google.com/public/basic.ics',
		url => 'http://frankfurt.pm',
	},
);

main();

sub main {
	my $days = 90;
	GetOptions( 'days=i' => \$days )
		or die "Usage: $0 [--days N] [url ...]\n";

	my @feeds
		= @ARGV ? map { { ics => $_, url => '' } } @ARGV : @DEFAULT_FEEDS;
	my $now = DateTime->now( time_zone => 'UTC' );
	my $end = $now->clone->add( days => $days );

	my $ua = LWP::UserAgent->new( timeout => 30 );
	my @events;

	for my $feed (@feeds) {
		my $res = $ua->get( $feed->{ics} );
		if ( !$res->is_success ) {
			warn "Failed to fetch $feed->{ics}: " . $res->status_line . "\n";
			next;
		}
		my $ics = $res->decoded_content;
		push @events, parse_ics( $ics, $now, $end, $feed->{url} );
	}

	@events = sort { $a->{begin} cmp $b->{begin} } @events;

	my $json = decode( 'utf-8',
		to_json( \@events, { utf8 => 1, pretty => 1, canonical => 1 } ) );
	binmode STDOUT, ':encoding(UTF-8)';
	print $json;
	return;
}

sub parse_ics {
	my ( $ics, $window_start, $window_end, $default_url ) = @_;

	my $cal = Data::ICal->new( data => $ics );
	if ( !$cal ) {
		warn "Failed to parse ICS data\n";
		return;
	}

	my $default_tz = 'UTC';
	if ( my $tz_prop = $cal->property('x-wr-timezone') ) {
		my $tz_name = $tz_prop->[0]->value;
		$default_tz = $tz_name
			if eval { DateTime::TimeZone->new( name => $tz_name ) };
	}

	my @vevents = grep { $_->ical_entry_type eq 'VEVENT' } @{ $cal->entries };

	my %overrides;
	my @singles;
	my @recurring;

	for my $vevent (@vevents) {
		my $uid_prop = $vevent->property('uid');
		my $uid      = $uid_prop ? $uid_prop->[0]->value : '';

		if ( my $rec_prop = $vevent->property('recurrence-id') ) {
			my $rec_dt = parse_ical_dt( $rec_prop->[0], $default_tz );
			$overrides{ "$uid|" . $rec_dt->epoch } = 1 if $rec_dt && $uid;
		}

		my $status_prop = $vevent->property('status');
		my $status      = $status_prop ? uc( $status_prop->[0]->value ) : '';
		next if $status eq 'CANCELLED';

		if ( $vevent->property('rrule') ) {
			push @recurring, $vevent;
		}
		else {
			push @singles, $vevent;
		}
	}

	my @results;

	for my $vevent (@singles) {
		my $dtstart = parse_event_dt( $vevent, 'dtstart', $default_tz );
		next unless $dtstart;
		next if $dtstart < $window_start || $dtstart > $window_end;

		my $dtend = parse_event_dt( $vevent, 'dtend', $default_tz );
		push @results, build_entry( $vevent, $dtstart, $dtend, $default_url );
	}

	for my $vevent (@recurring) {
		my $dtstart = parse_event_dt( $vevent, 'dtstart', $default_tz );
		next unless $dtstart;

		my $dtend    = parse_event_dt( $vevent, 'dtend', $default_tz );
		my $duration = $dtend ? $dtend->subtract_datetime($dtstart) : undef;

		my $uid_prop = $vevent->property('uid');
		my $uid      = $uid_prop ? $uid_prop->[0]->value : '';
		my %exdates  = collect_exdates( $vevent, $default_tz );

		my $rrule = $vevent->property('rrule')->[0]->value;
		my $set   = eval {
			DateTime::Format::ICal->parse_recurrence(
				recurrence => $rrule,
				dtstart    => $dtstart,
			);
		};
		if ( !$set ) {
			warn "Failed to parse RRULE '$rrule': $@\n";
			next;
		}

		my $iter
			= $set->iterator( start => $window_start, end => $window_end );
		while ( my $occ = $iter->next ) {
			if ( $occ->time_zone->is_floating ) {
				$occ->set_time_zone( $dtstart->time_zone );
			}
			next if $occ < $window_start || $occ > $window_end;
			my $epoch = $occ->epoch;
			next if $exdates{$epoch};
			next if $uid && $overrides{"$uid|$epoch"};

			my $occ_end
				= $duration ? $occ->clone->add_duration($duration) : undef;
			push @results,
				build_entry( $vevent, $occ, $occ_end, $default_url );
		}
	}

	return @results;
}

sub parse_event_dt {
	my ( $vevent, $prop_name, $default_tz ) = @_;
	my $props = $vevent->property($prop_name);
	return unless $props && @{$props};
	return parse_ical_dt( $props->[0], $default_tz );
}

sub parse_ical_dt {
	my ( $prop, $default_tz ) = @_;
	my $val    = $prop->value;
	my $params = $prop->parameters || {};
	my $tzid   = $params->{TZID};

	my $str = $tzid ? "TZID=$tzid:$val" : $val;
	my $dt  = eval { DateTime::Format::ICal->parse_datetime($str) };
	if ( !$dt && $tzid ) {
		$dt = eval { DateTime::Format::ICal->parse_datetime($val) };
	}
	return unless $dt;

	if ( $dt->time_zone->is_floating ) {
		$dt->set_time_zone($default_tz);
	}
	return $dt;
}

sub collect_exdates {
	my ( $vevent, $default_tz ) = @_;
	my %exdates;
	my $props = $vevent->property('exdate');
	return %exdates unless $props;

	for my $prop ( @{$props} ) {
		my $params = $prop->parameters || {};
		my $tzid   = $params->{TZID};
		for my $val ( split /,/, $prop->value ) {
			my $str = $tzid ? "TZID=$tzid:$val" : $val;
			my $dt  = eval { DateTime::Format::ICal->parse_datetime($str) };
			next unless $dt;
			$dt->set_time_zone($default_tz) if $dt->time_zone->is_floating;
			$exdates{ $dt->epoch } = 1;
		}
	}
	return %exdates;
}

sub build_entry {
	my ( $vevent, $dtstart, $dtend, $default_url ) = @_;

	my $w3c = DateTime::Format::W3CDTF->new( strict => 1 );

	my $title_prop = $vevent->property('summary');
	my $title      = $title_prop ? $title_prop->[0]->value : '';

	my $loc_prop  = $vevent->property('location');
	my $location  = $loc_prop ? $loc_prop->[0]->value : '';
	my $desc_prop = $vevent->property('description');
	my $desc      = $desc_prop ? $desc_prop->[0]->value : '';

	my $url = extract_url( $vevent, $location, $desc, $default_url );

	my $text = format_date_text( $dtstart, $dtend );
	if ( defined $location && length $location ) {
		$text .= " - $location";
	}

	my $entry = {
		begin => $w3c->format_datetime($dtstart),
		text  => $text,
		title => $title,
		url   => $url,
	};

	if ( $dtend && $dtend > $dtstart ) {
		$entry->{end} = $w3c->format_datetime($dtend);
	}

	if ( is_online( $location, $title ) ) {
		$entry->{online} = JSON::true;
	}

	return $entry;
}

sub extract_url {
	my ( $vevent, $location, $desc, $default_url ) = @_;

	if ( my $url_prop = $vevent->property('url') ) {
		return $url_prop->[0]->value if $url_prop->[0]->value;
	}
	if ( $location =~ m{^(https?://\S+)}i ) {
		return $1;
	}
	if ( $desc =~ m{(https?://[^\s<>"]+)}i ) {
		return $1;
	}
	return $default_url // '';
}

sub is_online {
	my ( $location, $title ) = @_;
	return 1 if $location =~ m{^https?://}i;
	return 1 if $location =~ m{\b(?:online|virtual|zoom|jitsi)\b}i;
	return 1 if $title    =~ m{\b(?:online|virtual)\b}i;
	return 0;
}

sub format_date_text {
	my ( $start, $end ) = @_;

	if ( !$end || $start->ymd eq $end->ymd ) {
		return sprintf '%s %d, %d', $start->month_name, $start->day,
			$start->year;
	}

	# All-day ICS events have exclusive DTEND at 00:00:00 of the following day
	my $display_end = $end->clone;
	if (   $start->hms eq '00:00:00'
		&& $end->hms eq '00:00:00'
		&& $end > $start )
	{
		$display_end->subtract( days => 1 );
	}

	if ( $start->ymd eq $display_end->ymd ) {
		return sprintf '%s %d, %d', $start->month_name, $start->day,
			$start->year;
	}
	if (   $start->year == $display_end->year
		&& $start->month == $display_end->month )
	{
		return sprintf '%s %d-%d, %d',
			$start->month_name, $start->day, $display_end->day, $start->year;
	}
	if ( $start->year == $display_end->year ) {
		return sprintf '%s %d - %s %d, %d',
			$start->month_name, $start->day,
			$display_end->month_name, $display_end->day, $start->year;
	}
	return sprintf '%s %d, %d - %s %d, %d',
		$start->month_name,       $start->day,       $start->year,
		$display_end->month_name, $display_end->day, $display_end->year;
}
