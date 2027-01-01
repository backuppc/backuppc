#============================================================= -*-perl-*-
#
# BackupPC::Storage::Text package
#
# DESCRIPTION
#
#   This library defines a BackupPC::Storage::Text class that implements
#   BackupPC's persistent state storage (config, host info, backup
#   and restore info) using text files.
#
# AUTHOR
#   Craig Barratt  <cbarratt@users.sourceforge.net>
#
# COPYRIGHT
#   Copyright (C) 2004-2020  Craig Barratt
#
#   This program is free software: you can redistribute it and/or modify
#   it under the terms of the GNU General Public License as published by
#   the Free Software Foundation, either version 3 of the License, or
#   (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#   GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
#========================================================================
#
# Version 4.3.3, released 6 Jun 2020.
#
# See http://backuppc.sourceforge.net.
#
#========================================================================

package BackupPC::Storage::Text;

use strict;
use vars qw(%Conf %Status %Info);
use Data::Dumper;
use File::Copy;
use File::Path;
use IO::Handle;

# Configure Data::Dumper for consistent output with Perl 5.38+
$Data::Dumper::Useqq    = 1;
$Data::Dumper::Sortkeys = 1;
$Data::Dumper::Terse    = 1;
use Fcntl    qw/:flock/;
use POSIX    qw(:signal_h);
use Storable qw(store retrieve fd_retrieve store_fd);

sub new
{
    my $class = shift;
    my($flds, $paths) = @_;

    my $s = bless {%$flds, %$paths}, $class;
    return $s;
}

sub setPaths
{
    my $class = shift;
    my($paths) = @_;

    foreach my $v ( keys(%$paths) ) {
        $class->{$v} = $paths->{$v};
    }
}

sub BackupInfoRead
{
    my($s, $host) = @_;
    my(@Backups, $bkFd);

    $s->{BackupInfoError} = undef;
    my $lock = $s->lockDir("$s->{TopDir}/pc/$host");
    if ( open($bkFd, "$s->{TopDir}/pc/$host/backups") ) {
        binmode($bkFd);
        while ( <$bkFd> ) {
            s/[\n\r]+//;
            next if ( !/^(\d+\t(incr|full|partial|active).*)/ );
            $_ = $1;
            @{$Backups[@Backups]}{@{$s->{BackupFields}}} = split(/\t/);
        }
        $s->{BackupInfoError} = "can't read $s->{TopDir}/pc/$host/backups: $!" if ( $bkFd->error() );
        close($bkFd);
    } elsif ( !$!{ENOENT} ) {
        $s->{BackupInfoError} = "can't open $s->{TopDir}/pc/$host/backups: $!";
    }
    $s->unlockDir($lock);
    for ( my $i = 0 ; $i < @Backups ; $i++ ) {
        #
        # Default the version field.  Prior to 3.0.0 the xferMethod
        # field is empty, so we use that to figure out the version.
        #
        if ( $Backups[$i]{version} eq "" ) {
            if ( $Backups[$i]{xferMethod} eq "" ) {
                $Backups[$i]{version} = "2.1.2";
            } else {
                $Backups[$i]{version} = "3.0.0";
            }
        }
        #
        # Reconstitue share2path into a hash
        #
        if ( $Backups[$i]{share2path} ne "" ) {
            my $str = $Backups[$i]{share2path};
            $str =~ s{%(..)}{chr(hex($1))}eg;
            $Backups[$i]{share2path} = eval $str;
            if ( $@ ) {
                print(STDERR "BackupInfoRead: host $host: can't rebuild share2path from $str\n");
            }
        }
        $Backups[$i]{comment} =~ s{%(..)}{chr(hex($1))}eg;
    }
    return @Backups;
}

sub BackupInfoWrite
{
    my($s, $host, @Backups) = @_;
    my($i, $contents);

    #
    # if the list wasn't read completely, the other backups would be lost
    #
    return $s->{BackupInfoError} if ( defined($s->{BackupInfoError}) );

    #
    # Generate the file contents
    #
    for ( $i = 0 ; $i < @Backups ; $i++ ) {
        my %b = %{$Backups[$i]};
        if ( ref($b{share2path}) eq 'HASH' ) {
            my $dump = Data::Dumper->new([$b{share2path}]);
            $dump->Indent(0);
            $dump->Sortkeys(1);
            $dump->Terse(1);
            $dump->Useqq(1);    # Ensure consistent quoting behavior
            my $value = $dump->Dump;
            $value =~ s{([%\t\n\r])}{sprintf("%%%02x", ord($1))}eg;
            $b{share2path} = $value;
        }
        $b{comment} =~ s{([%\t\n\r])}{sprintf("%%%02x", ord($1))}eg;
        $contents .= join("\t", @b{@{$s->{BackupFields}}}) . "\n";
    }

    #
    # Write the file
    #
    return $s->TextFileWrite("$s->{TopDir}/pc/$host/backups", $contents);
}

sub RestoreInfoRead
{
    my($s, $host) = @_;
    my(@Restores, $resFd);

    my $lock = $s->lockDir("$s->{TopDir}/pc/$host");
    if ( open($resFd, "$s->{TopDir}/pc/$host/restores") ) {
        binmode($resFd);
        while ( <$resFd> ) {
            s/[\n\r]+//;
            next if ( !/^(\d+.*)/ );
            $_ = $1;
            @{$Restores[@Restores]}{@{$s->{RestoreFields}}} = split(/\t/);
        }
        close($resFd);
    }
    $s->unlockDir($lock);
    return @Restores;
}

sub RestoreInfoWrite
{
    my($s, $host, @Restores) = @_;
    my($i, $contents);

    #
    # Generate the file contents
    #
    for ( $i = 0 ; $i < @Restores ; $i++ ) {
        my %b = %{$Restores[$i]};
        $contents .= join("\t", @b{@{$s->{RestoreFields}}}) . "\n";
    }

    #
    # Write the file
    #
    return $s->TextFileWrite("$s->{TopDir}/pc/$host/restores", $contents);
}

sub ArchiveInfoRead
{
    my($s, $host) = @_;
    my(@Archives, $archFd);

    my $lock = $s->lockDir("$s->{TopDir}/pc/$host");
    if ( open($archFd, "$s->{TopDir}/pc/$host/archives") ) {
        binmode($archFd);
        while ( <$archFd> ) {
            s/[\n\r]+//;
            next if ( !/^(\d+.*)/ );
            $_ = $1;
            @{$Archives[@Archives]}{@{$s->{ArchiveFields}}} = split(/\t/);
        }
        close($archFd);
    }
    $s->unlockDir($lock);
    return @Archives;
}

sub ArchiveInfoWrite
{
    my($s, $host, @Archives) = @_;
    my($i, $contents);

    #
    # Generate the file contents
    #
    for ( $i = 0 ; $i < @Archives ; $i++ ) {
        my %b = %{$Archives[$i]};
        $contents .= join("\t", @b{@{$s->{ArchiveFields}}}) . "\n";
    }

    #
    # Write the file
    #
    return $s->TextFileWrite("$s->{TopDir}/pc/$host/archives", $contents);
}

#
# Lock the text files in a directory.  Until unlockDir() is called, signals are blocked: if a signal
# handler calls one of the functions here again, it would wait forever for its own lock.
#
sub lockDir
{
    my($s, $dir) = @_;
    my $lock = {signals => POSIX::SigSet->new()};
    my $all  = POSIX::SigSet->new();

    $all->fillset();
    sigprocmask(SIG_SETMASK, $all, $lock->{signals});
    if ( open($lock->{fd}, ">", "$dir/LOCK") ) {
        flock($lock->{fd}, LOCK_EX);
    } else {
        delete($lock->{fd});
    }
    return $lock;
}

sub unlockDir
{
    my($s, $lock) = @_;

    close($lock->{fd}) if ( $lock->{fd} );
    sigprocmask(SIG_SETMASK, $lock->{signals});
}

#
# Write a text file as safely as possible.  We write to
# a new file, verify the file, and the rename the file.
# The previous version of the file is renamed with a
# .old extension.
#
sub TextFileWrite
{
    my($s, $file, $contents) = @_;
    my($fileOk, $fd);

    (my $dir = $file) =~ s{(.+)/(.+)}{$1};

    if ( !-d $dir ) {
        eval { mkpath($dir, 0, 0775) };
        return "TextFileWrite: can't create directory $dir" if ( $@ );
    }
    #
    # Other programs use the same $file.new, so lock it before it is written
    #
    my $lock = $s->lockDir($dir);
    my $error;
    if ( open($fd, ">", "$file.new") ) {
        binmode($fd);
        #
        # Write it to the disk before it replaces the previous version, otherwise it can
        # be empty after a power failure.  Some file systems don't support this.
        #
        my $ok = print($fd $contents) && $fd->flush();
        $ok = 0 if ( $ok && !$fd->sync() && !($!{EINVAL} || $!{ENOSYS} || $!{EOPNOTSUPP}) );
        $ok = 0 if ( !close($fd) );
        #
        # verify the file
        #
        if ( $ok && open($fd, "<", "$file.new") ) {
            binmode($fd);
            $fileOk = join("", <$fd>) eq $contents;
            close($fd);
            $error = "TextFileWrite: Failed to verify $file.new" if ( !$fileOk );
        }
        #
        # use same gid as original file
        #
        my $uid = (stat("$file.new"))[4];
        my $gid = (stat($file))[5];
        chown($uid, $gid, "$file.new") if ( defined($uid) && defined($gid) );
    }
    if ( $fileOk ) {
        #
        # Keep the previous version, if possible.  $file must exist all the time: if we are
        # killed while the list of backups doesn't exist, all the backups of the host are lost.
        #
        if ( -s "$file" ) {
            unlink("$file.old") if ( -f "$file.old" );
            if ( !link("$file", "$file.old") && copy("$file", "$file.old") ) {
                chmod((stat("$file"))[2] & 07777, "$file.old");
            }
        }
        $error = "TextFileWrite: can't rename $file.new to $file ($!)" if ( !rename("$file.new", "$file") );
    } else {
        $error ||= "TextFileWrite: Failed to write $file.new";
    }
    $s->unlockDir($lock);
    return $error;
}

sub ConfigPath
{
    my($s, $host) = @_;

    return "$s->{ConfDir}/config.pl" if ( !defined($host) );
    if ( $s->{useFHS} ) {
        return "$s->{ConfDir}/pc/$host.pl";
    } else {
        return "$s->{TopDir}/pc/$host/config.pl"
          if ( -f "$s->{TopDir}/pc/$host/config.pl" );
        return "$s->{ConfDir}/$host.pl"
          if ( $host ne "config" && -f "$s->{ConfDir}/$host.pl" );
        return "$s->{ConfDir}/pc/$host.pl";
    }
}

sub ConfigDataRead
{
    my($s, $host, $prevConfig) = @_;
    my($ret, $mesg, $config, @configs);

    #
    # TODO: add lock
    #
    my $conf       = $prevConfig || {};
    my $configPath = $s->ConfigPath($host);

    push(@configs, $configPath) if ( -f $configPath );
    foreach $config ( @configs ) {
        %Conf = %$conf;
        if ( !defined($ret = do $config) && ($! || $@) ) {
            $mesg = "Couldn't open $config: $!"    if ( $! );
            $mesg = "Couldn't execute $config: $@" if ( $@ );
            $mesg =~ s/[\n\r]+//;
            return ($mesg, $conf);
        }
        %$conf = %Conf;
    }

    #
    # Promote BackupFilesOnly and BackupFilesExclude to hashes
    #
    foreach my $param ( qw(BackupFilesOnly BackupFilesExclude) ) {
        next if ( !defined($conf->{$param}) || ref($conf->{$param}) eq "HASH" );
        $conf->{$param} = [$conf->{$param}]
          if ( ref($conf->{$param}) ne "ARRAY" );
        $conf->{$param} = {"*" => $conf->{$param}};
    }

    #
    # Handle backward compatibility with defunct BlackoutHourBegin,
    # BlackoutHourEnd, and BlackoutWeekDays parameters.
    #
    if ( defined($conf->{BlackoutHourBegin}) ) {
        push(
            @{$conf->{BlackoutPeriods}},
            {
                hourBegin => $conf->{BlackoutHourBegin},
                hourEnd   => $conf->{BlackoutHourEnd},
                weekDays  => $conf->{BlackoutWeekDays},
            }
        );
        delete($conf->{BlackoutHourBegin});
        delete($conf->{BlackoutHourEnd});
        delete($conf->{BlackoutWeekDays});
    }

    #
    # Check that certain settings have valid values
    #
    if (   $conf->{BackupPCNightlyPeriod} != 1
        && $conf->{BackupPCNightlyPeriod} != 2
        && $conf->{BackupPCNightlyPeriod} != 4
        && $conf->{BackupPCNightlyPeriod} != 8
        && $conf->{BackupPCNightlyPeriod} != 16 ) {
        $conf->{BackupPCNightlyPeriod} = 1;
    }
    if (   $conf->{PoolSizeNightlyUpdatePeriod} != 0
        && $conf->{PoolSizeNightlyUpdatePeriod} != 1
        && $conf->{PoolSizeNightlyUpdatePeriod} != 2
        && $conf->{PoolSizeNightlyUpdatePeriod} != 4
        && $conf->{PoolSizeNightlyUpdatePeriod} != 8
        && $conf->{PoolSizeNightlyUpdatePeriod} != 16 ) {
        $conf->{PoolSizeNightlyUpdatePeriod} = 16;
    }

    return (undef, $conf);
}

sub ConfigDataWrite
{
    my($s, $host, $newConf) = @_;

    my $configPath = $s->ConfigPath($host);

    my($err, $contents) = $s->ConfigFileMerge("$configPath", $newConf);
    if ( defined($err) ) {
        return $err;
    } else {
        #
        # Write the file
        #
        return $s->TextFileWrite($configPath, $contents);
    }
}

sub ConfigFileMerge
{
    my($s, $inFile, $newConf) = @_;
    my($contents, $skipExpr, $fakeVar, $configFd);
    my $done = {};

    if ( -f $inFile ) {
        #
        # Match existing settings in current config file
        #
        open($configFd, $inFile)
          || return ("ConfigFileMerge: can't open/read $inFile", undef);
        binmode($configFd);

        while ( <$configFd> ) {
            if ( /^\s*\$Conf\{([^}]*)\}\s*=(.*)/ ) {
                my $var = $1;
                $skipExpr = "\$fakeVar = $2\n";
                if ( exists($newConf->{$var}) ) {
                    my $d = Data::Dumper->new([$newConf->{$var}]);
                    $d->Indent(1);
                    $d->Terse(1);
                    $d->Sortkeys(1);
                    $d->Useqq(1);        # Ensure consistent quoting behavior for Perl 5.38+
                    $d->Quotekeys(0);    # Don't quote keys unnecessarily
                    my $value = $d->Dump;
                    $value =~ s/(.*)\n/$1;\n/s;
                    $contents .= "\$Conf{$var} = " . $value;
                    $done->{$var} = 1;
                }
            } elsif ( defined($skipExpr) ) {
                $skipExpr .= $_;
            } else {
                $contents .= $_;
            }
            if ( defined($skipExpr) && ($skipExpr =~ /^\$fakeVar = *<</ || $skipExpr =~ /;[\n\r]*$/) ) {
                #
                # if we have a complete expression, then we are done
                # skipping text from the original config file.
                #
                $skipExpr = $1 if ( $skipExpr =~ /(.*)/s );
                eval($skipExpr);
                $skipExpr = undef if ( $@ eq "" );
            }
        }
        close($configFd);
    }

    #
    # Add new entries not matched in current config file
    #
    foreach my $var ( sort(keys(%$newConf)) ) {
        next if ( $done->{$var} );
        my $d = Data::Dumper->new([$newConf->{$var}]);
        $d->Indent(1);
        $d->Terse(1);
        $d->Sortkeys(1);
        $d->Useqq(1);        # Ensure consistent quoting behavior for Perl 5.38+
        $d->Quotekeys(0);    # Don't quote keys unnecessarily
        my $value = $d->Dump;
        $value =~ s/(.*)\n/$1;\n/s;
        $contents .= "\$Conf{$var} = " . $value;
        $done->{$var} = 1;
    }
    return (undef, $contents);
}

#
# Return the mtime of the config file
#
sub ConfigMTime
{
    my($s) = @_;
    return (stat($s->ConfigPath()))[9];
}

sub StatusDataRead
{
    my($s) = @_;
    my($ret, $mesg);

    %Status = ();
    %Info   = ();
    if (   -f "$s->{LogDir}/status.pl"
        && !defined($ret = do "$s->{LogDir}/status.pl")
        && ($! || $@) ) {
        $mesg = "Couldn't open $s->{LogDir}/status.pl: $!"    if ( $! );
        $mesg = "Couldn't execute $s->{LogDir}/status.pl: $@" if ( $@ );
        $mesg =~ s/[\n\r]+//;
        rename("$s->{LogDir}/status.pl", "$s->{LogDir}/status.pl.bad");
        return ($mesg, undef);
    }
    return (\%Status, \%Info);
}

sub StatusDataWrite
{
    my($s, $status, $info) = @_;

    my($dump) = Data::Dumper->new([$info, $status], [qw(*Info *Status)]);
    $dump->Indent(1);
    my $text = $dump->Dump;
    $s->TextFileWrite("$s->{LogDir}/status.pl", $text);
}

#
# Returns information from the host file in $s->{ConfDir}/hosts.
# With no argument a ref to a hash of hosts is returned.  Each
# hash contains fields as specified in the hosts file.  With an
# argument a ref to a single hash is returned with information
# for just that host.
#
sub HostInfoRead
{
    my($s, $host) = @_;
    my(%hosts, @hdr, @fld, $hostFd);

    $s->{HostInfoError} = undef;
    my $lock = $s->lockDir($s->{ConfDir});
    if ( !open($hostFd, "$s->{ConfDir}/hosts") ) {
        $s->{HostInfoError} = "can't open $s->{ConfDir}/hosts: $!";
        print(STDERR "Can't open $s->{ConfDir}/hosts\n");
        $s->unlockDir($lock);
        return {};
    }
    binmode($hostFd);
    while ( <$hostFd> ) {
        s/[\n\r]+//;
        s/#.*//;
        s/\s+$//;
        next if ( /^\s*$/ || !/^([\w\.\\-]+\s+.*)/ );
        #
        # Split on white space, except if preceded by \
        # using zero-width negative look-behind assertion
        # (always wanted to use one of those).
        #
        @fld = split(/(?<!\\)\s+/, $1);
        #
        # Remove any \
        #
        foreach ( @fld ) {
            s{\\(\s)}{$1}g;
        }
        if ( @hdr ) {
            if ( defined($host) ) {
                next if ( lc($fld[0]) ne lc($host) );
                @{$hosts{lc($fld[0])}}{@hdr} = @fld;
                close($hostFd);
                $s->unlockDir($lock);
                return \%hosts;
            } else {
                @{$hosts{lc($fld[0])}}{@hdr} = @fld;
            }
        } else {
            @hdr = @fld;
        }
    }
    $s->{HostInfoError} = "can't read $s->{ConfDir}/hosts: $!" if ( $hostFd->error() );
    close($hostFd);
    $s->unlockDir($lock);
    return \%hosts;
}

#
# Writes new hosts information to the hosts file in $s->{ConfDir}/hosts.
# With no argument a ref to a hash of hosts is returned.  Each
# hash contains fields as specified in the hosts file.  With an
# argument a ref to a single hash is returned with information
# for just that host.
#
sub HostInfoWrite
{
    my($s, $hosts) = @_;
    my($gotHdr, @fld, $hostText, $contents, $hostFd);

    if ( !open($hostFd, "$s->{ConfDir}/hosts") ) {
        return "Can't open $s->{ConfDir}/hosts";
    }
    foreach my $host ( keys(%$hosts) ) {
        my $name = "$hosts->{$host}{host}";
        my $rest = "\t$hosts->{$host}{dhcp}\t$hosts->{$host}{user}\t$hosts->{$host}{moreUsers}";
        $name =~ s/ /\\ /g;
        $rest =~ s/ //g;
        $hostText->{$host} = $name . $rest;
    }
    binmode($hostFd);
    while ( <$hostFd> ) {
        s/[\n\r]+//;
        if ( /^\s*$/ || /^\s*#/ ) {
            $contents .= $_ . "\n";
            next;
        }
        if ( !$gotHdr ) {
            $contents .= $_ . "\n";
            $gotHdr = 1;
            next;
        }
        @fld = split(/(?<!\\)\s+/, $1);
        #
        # Remove any \
        #
        foreach ( @fld ) {
            s{\\(\s)}{$1}g;
        }
        if ( defined($hostText->{$fld[0]}) ) {
            $contents .= $hostText->{$fld[0]} . "\n";
            delete($hostText->{$fld[0]});
        }
    }
    foreach my $host ( sort(keys(%$hostText)) ) {
        $contents .= $hostText->{$host} . "\n";
        delete($hostText->{$host});
    }
    close($hostFd);

    #
    # Write and verify the new host file
    #
    return $s->TextFileWrite("$s->{ConfDir}/hosts", $contents);
}

#
# Return the mtime of the hosts file
#
sub HostsMTime
{
    my($s) = @_;
    return (stat("$s->{ConfDir}/hosts"))[9];
}

1;
