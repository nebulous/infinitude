package CarBus;
use Moo;
use CarBus::Frame;
use CarBus::Device;
use CarBus::SAM;
use Scalar::Util qw/blessed/;
use IO::Select;

# for choosing queued write transmit time
use Time::HiRes qw( gettimeofday tv_interval );
my $last_read_time = [];

has fh => (is=>'ro', isa=>sub{
    die 'fh must be an IO::Handle or subclass thereof' unless
        defined blessed($_[0]) and $_[0]->isa('IO::Handle');
});
has iosel => ( is=>'ro', lazy=>1, default=>sub{
    my $self = shift;
    return IO::Select->new($self->fh);
});
has buffer => (is=>'rw', default=>'');
has name => (is=>'ro', lazy=>1, default => sub {
    return join('-',ref($_[0]->fh), int(rand()*9999));
});
has devices => (is=>'rw',default=>sub{{}});
has handlers => (is=>'rw', default=>sub{[\&_track_registers]});

use constant MIN_FRAME => 10;
use constant MAX_FRAME => 266;
use constant MAX_BUFFER => 2*MAX_FRAME;

# for setting write() priority
use constant QUEUED => 1;	# for SAM Queries to oother devices
use constant IMMEDIATE => 0;	# for SAM replies to external queries
my @write_queue = ();

sub BUILDARGS {
  my ( $class, @args ) = @_;
  unshift @args, "fh" if @args % 2 == 1;
  my $argref = { @args };
  $argref->{fh}->blocking(0);
  return $argref;
};


sub get_frame {
    my $self = shift;
    my $string = shift;
    $self->push_stream($string) if $string;

    my $attempts = 0;
    $self->fh_fill() unless $string;
    return unless $self->buflen >= MIN_FRAME;

    while ($attempts++ < $self->buflen) {
        my $data_len = ord(substr($self->buffer,4,1));
        my $frame_len = MIN_FRAME+$data_len;
        if ($self->buflen >= $frame_len ) {
            if (my $frame_string = substr($self->buffer,0,$frame_len)) {
                my $cbf = CarBus::Frame->new($frame_string);
                if ($cbf->valid) {
                    $self->shift_stream($frame_len);
                    $self->run_handlers($cbf);
                    $cbf->{busname} = $self->name;
                    return $cbf;
                }
            }
            $self->shift_stream(1);
        }
        $self->fh_fill() unless $string;
    }
    return undef;
}

sub fh_fill {
    my $self = shift;
    return unless $self->fh;
    unless ($self->iosel->can_read(0)) {
	# don't wait if nothing to read, but do try to send queued messages;
	#   setting the can_read timeout to 0 indicates don't block here,
	#   which would delay IMMEDIATE SAM replies in $self->write
	# NOTE: on Linux, the can_read(time) parameter appears to be ignored,
	#   even setting it to 5 seconds does not cause the process to block
	#   here; setting stty: min=255 (bytes) and time=255 (tenths of sec)
	#   also has no effect; the can-read call seems to return immediately,
	#   regardless
	#
	# delay queued writes if the bus is not likely to be clear,
	# wait until at least 50ms after the last read; this won't prevent
	# all collisions, but it does reduce them to about 0.2% of
	# transmissions;
	# 50ms is the interval in which any device must reply to a query
	#
	# the thermostat makes groups of queries using less than 50ms between 
	# each; and when it pauses from queries, the gap is almost always
	# significantly longer than 50ms
	return if tv_interval($last_read_time) < 0.05;
	# go write a queue entry, fetch next from queue
    	my $frame = shift @write_queue;
	return unless defined $frame;
	$self->fh->syswrite($frame->struct->{raw});
	return;
    }
    my $buf = '';
    my $len = $self->fh->sysread($buf, MAX_BUFFER-$self->buflen);
    $self->push_stream($buf) if defined $len;
    # record time whenever we receive characters
    $last_read_time = [gettimeofday];
    return $len;
}

sub buflen {
	my $self = shift;
	return length($self->buffer);
}

sub push_stream {
	my $self = shift;
	my ($input) = @_;
	return unless defined $input;
	$self->buffer($self->buffer().$input);
	$self->shift_stream($self->buflen - MAX_BUFFER);
}

sub shift_stream {
	my $self = shift;
	my ($byte_num) = @_;
	return if $byte_num<1;
	$byte_num = $self->buflen if $self->buflen<$byte_num;
	$self->buffer(substr($self->buffer,$byte_num));
}

sub write {
    my $self = shift;
    my $frame = shift;
    my $queue_flag = shift; # 1=queue queries, else immediate write for replies
    $frame->frame;  # ensure raw bytes are computed
    if ($queue_flag == $self->QUEUED) {
	# don't immediately write everything to the bus, which causes lots of 
	# collisions, rather QUEUE writes that are queries by SAM or ZC
	# and let fh_fill() manage writing when the bus appears to be idle, 
	push @write_queue, $frame;
    } else {
	# for replies to queries directed to SAM or Zone Controller, write 
	# IMMEDIATEly
	$self->fh->syswrite($frame->struct->{raw});
    }
}

# Generic read - works for any device
sub read_register {
    my $self = shift;
    my ($dst, $table, $row, $opt) = @_;
    $opt //= {};
    my $frame = CarBus::Frame->new(
        src     => $opt->{src} // 'FakeSAM',
        src_bus => $opt->{src_bus} // 1,
        dst     => $dst,
        dst_bus => $opt->{dst_bus} // 1,
        cmd     => 'read',
        payload_raw => pack("C*", 0, $table, $row),
    );
    $self->write($frame, $self->QUEUED);
    return $frame;
}

# Generic write - works for any device
sub write_register {
    my $self = shift;
    my ($dst, $table, $row, $value, $opt) = @_;
    $opt //= {};
    my $frame = CarBus::Frame->new(
        src     => $opt->{src} // 'FakeSAM',
        src_bus => $opt->{src_bus} // 1,
        dst     => $dst,
        dst_bus => $opt->{dst_bus} // 1,
        cmd     => 'write',
        payload_raw => pack("C*", 0, $table, $row) . $value,
    );
    $self->write($frame, $self->QUEUED);
    return $frame;
}

# Legacy method - now uses read_register
# Interrogates Thermostat registers
sub samreq {
    my $self = shift;
    my ($table, $row, $frameopts) = @_;
    return $self->read_register('Thermostat', $table, $row, $frameopts);
}


sub device_names {return [keys %{shift->devices}] }

# Default handler to track device registers
sub _track_registers {
    my ($self, $frame) = @_;
    my $fs = $frame->struct;
    $self->devices->{$fs->{src}}//={} ;
    if ($fs->{payload_hex} ne '00'.($fs->{reg_string}||'')) {
        $self->devices->{$fs->{src}}->{$fs->{reg_string}}//={  payload_hex=>$fs->{payload_hex} } if $fs->{reg_string};
        $self->devices->{$fs->{src}}->{$fs->{reg_string}}->{payload} = $fs->{payload} if $fs->{payload};
    }
}

sub run_handlers {
    my $self = shift;
    my $frame = shift;
    foreach my $handler (@{ $self->handlers }) {
        $handler->($self, $frame);
    }
}



package CarBus::Bridge;
use Moo;

has buslist => (is=>'ro');

sub drive {
    my $self = shift;
    my @frames = ();
    foreach my $srcbus (@{$self->buslist}) {
        if (my $frame = $srcbus->get_frame()) {
            push(@frames,$frame);
            # Skip forwarding if both src and dst are on the source bus
            next if exists $srcbus->devices->{ $frame->struct->{src} }
                and exists $srcbus->devices->{ $frame->struct->{dst} };
            foreach my $dstbus (@{$self->buslist}) {
                next if $srcbus == $dstbus;
                my $write = 0;
                $write ||= 'broadcast' if $frame->struct->{dst} eq 'Broadcast';
                $write ||= 'device' if $dstbus->devices->{ $frame->struct->{dst} };
                $write ||= 'new' unless scalar @{$dstbus->device_names};
                #p $frame->struct if $write;
                $dstbus->write($frame, $self->QUEUED) if $write;
            }
        }
    }
    return @frames;
}

sub write {
    my $self = shift;
    my $frame = shift;
    $_->write($frame, $self->QUEUED) for @{$self->buslist};
}

1;
