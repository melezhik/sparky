use Cro::HTTP::Server;
use Cro::HTTP::Router;
use Cro::HTTP::Client;
use Cro::WebApp::Template;
use Cro::HTTP::Auth::Basic;
use Cro::HTTP::Router::WebSocket;
use Cro::WebSocket::Message;

use DBIish;
use Sparky;
use Sparky::Security;
use Sparky::HTML;
use Sparky::Utils;
use YAMLish;
use Text::Markdown;
use Sparky::Job;
use Sparky::Utils;
use JSON::Fast;
use DBIish::Pool;

my $root = %*ENV<SPARKY_ROOT> || %*ENV<HOME> ~ '/.sparky/projects';

my $reports-dir = "$root/.reports";

sub create-cro-app ($pool) {

  my $application = route { 

  get -> 'livereport', $project, $build_id, $key {
    web-socket -> $incoming {
        supply {
            my $last_e = 0;
            whenever $incoming -> $message {
                my $done = False;
                my @chunk;
                my $i = 0;
                my $j = 0;
                while True  {
                  my @data = "$reports-dir/$project/build-$build_id.txt".IO.lines;
                  for @data[$last_e .. *] -> $l {
                    my $msg = "{$l}";
                    if sparky-api-token() {
                      $msg.=subst(sparky-api-token(),"*******",:g);
                    }
                    @chunk.push($msg);
                    #emit($msg);
                  }
                  $i++; $j++; sleep(1);
                  # we send data back to browser via web socket if
                  # at least one of the following conditions is true:
                  # - during first 10 seconds (every second )
                  # - size of accumulated data chunk is more then 100 lines
                  # - (after first 100 seconds ) every 10 seconds
                  # in all cases we emit no more then 100 messages at once
                  if @chunk.elems > 0 and (@chunk.elems >= 100 or $i <= 10 or $j >= 10) {
                    my $k = 1;
                    while (@chunk.elems and $k <= 100) {
                      my $d = shift @chunk;
                      emit($d);
                      $k++;
                    }
                    $j = 0;
                    say("ws: send data to client: {$k-1} lines");
                  }
                  $last_e = @data.elems;
                  #if trigger-exists($root,$project,$key) {
                    #$done = True;
                  #  say "ws: job in queue";
                    #last(); 
                  #} elsif job-state-exists($root,$project,$key) && 
                  #  ( 
                  #    job-state($root,$project,$key) == -1 or 
                  #    job-state($root,$project,$key) == 1 
                  #  ) { 
                  # get state from file cache if cache exists
                  #  say "ws: done - job has finished (cache state): {job-state($root,$project,$key)}";
                  #  $done = True;
                  #  last();
                    #content 'text/plain', "{job-state($root,$project,$key)}"
                  #} else {
      
                    my $dbh = $pool ?? $pool.get-connection() !! get-dbh();
  
                    my $sth = $dbh.prepare("SELECT state, description, dt FROM builds where project = '{$project}' and job_id = '{$key}'");

                    $sth.execute();

                    my @r = $sth.allrows(:array-of-hash);

                    my $state = @r[0]<state>;

                    $sth.finish;

                    $dbh.dispose;

                  if $state.defined {
                    if $state == -1 or $state == -11 or $state == 1 {
                      say "ws: done - job has finsihed - state: [$state]";
                      $done = True;
                      last();
                    }
                  } else {
                    say "ws: done - job not found";
                    $done = True;
                    last();
                  }
                }

                my @data = "$reports-dir/$project/build-$build_id.txt".IO.lines;
                for @data[$last_e .. *] -> $l {
                  my $msg = "{$l}";
                  if sparky-api-token() {
                    $msg.=subst(sparky-api-token(),"*******",:g);
                  }
                  @chunk.push($msg);
                }

                if @chunk.elems > 0 {
                  emit(@chunk.join("\n"));
                  @chunk = ();
                }

                if $done {
                  emit "---";
                  done 
                }
            }
        }
    }
  }

  post -> 'build', 'project', $project, :$user is cookie, :$token is cookie {
    
    if check-user($user, $token, $project) {

      my $id = "{(now * 1000).Int}.{(100_000..999_999).pick}";

      my %trigger = %(
        description =>  "triggered by user $user",
      );

      mkdir "$root/$project/.triggers";

      spurt "$root/$project/.triggers/$id", %trigger.perl;

      content 'text/plain', "$id";

    } else {

      forbidden 

    }

  }

  post -> 'build-with-tags', 'project', $project, :$user is cookie, :$token is cookie {

    if check-user($user, $token, $project) {

      my $id = "{(now * 1000).Int}.{(100_000..999_999).pick}";

      request-body  -> (:$tags?, :$description?) {

        mkdir "$root/$project/.triggers";

        my %trigger = %(
          description => $description || "triggered by user $user",
          sparrowdo => %(
            tags => $tags || "",
          ),
        );
        spurt "$root/$project/.triggers/$id", %trigger.perl;

      }

      content 'text/plain', "$id";

    } else {

      forbidden;

    }

  }

  post -> 'build', 'project', $project, $key, :$user is cookie, :$token is cookie {

    if check-user($user, $token, $project) {

      if "$root/$project/sparky.yaml".IO ~~ :e or sparky-allow-rebuild-spawn() {

        mkdir "$root/$project/.triggers";

        my $postfix = "{(100_000..999_999).pick}";

        copy "$root/../work/$project/.triggers/$key", "$root/$project/.triggers/{$key}.{$postfix}";

        content 'text/plain', "{$key}.{$postfix}";

      } else {

        bad-request 'text/plain', 'rebuilding for project without sparky.yaml is forbidden';

      }

    } else {
      forbidden;
    }
    
  }

  post -> 'cancel', 'project', $project, $key, :$user is cookie, :$token is cookie {

    if check-user($user, $token, $project) {

      mkdir "$root/$project/.triggers";

      spurt "$root/../work/$project/.states/$key.terminate", "";

      content 'text/plain', "{$key}.terminate";

    } else {

      #content "text/plain", "OK";
      forbidden;

    }
    
  }

  #
  # SparkyJobApi methods
  #

  post -> 'queue', :$token? is header {

    if sparky-api-token() and ( ! $token || (sparky-api-token() ne $token) ) {

      forbidden("text/plain","bad token");

    } else {

      my $res;

      request-body -> %json {

        try { 

          $res = job-queue-fs(%json<config>,%json<trigger>,%json<sparrowfile>,%json<sparrowdo-config>);

          CATCH {
            default {
              my $err = "Error {.^name}, : , {.Str}";
              say ">> queue: error: $err";
              $res = to-json({ error => $err });
            }
          }
        }

      }

      say ">> queue: res: $res";
      content 'application/json', $res;

    }

  }

  post -> 'stash', :$token? is header  {

    if sparky-api-token() and ( ! $token || (sparky-api-token() ne $token) ) {

      forbidden("text/plain","bad token");

    } else {

      my $res;

      request-body -> %json {

        try { 

          $res = put-job-stash(%json<config>,%json<data>);

          CATCH {
            default {
              my $err = "Error {.^name}, : , {.Str}";
              $res = to-json({ error => $err });
            }
          }
        }

      }

      content 'application/json', $res;

    }

  }

  get -> 'stash', $project, $key   {

      content 'application/json', get-job-stash($project,$key);

  }

  put -> 'file', 'project', $project, 'job', $job-id, 'filename', $filename, :$token? is header  {

    if sparky-api-token() and ( ! $token || (sparky-api-token() ne $token) ) {

      forbidden("text/plain","bad token");

    } else {

      my $res;

      request-body-blob  -> $data {

        try { 

          $res = put-job-file($project,$job-id,$filename,$data);

          CATCH {
            default {
              my $err = "Error {.^name}, : , {.Str}";
              $res = to-json({ error => $err });
            }
          }
        }

      }

      content 'application/json', $res;

    }

  }

  get -> 'file', $project, $key, $filepath  {

      if get-job-file($project,$key,$filepath).IO ~~ :f {
        content 'application/octet-stream', slurp(get-job-file($project,$key,$filepath),:bin);
      } else {
        not-found()
      } 
  }

  get -> 'file_view', $project, $key, $filepath  {

      if get-job-file($project,$key,$filepath).IO ~~ :f {
        content 'text/plain', slurp(get-job-file($project,$key,$filepath));
      } else {
        not-found()
      } 
  }

  #
  # End of SparkyJobApi methods
  #

  # home page

  get -> '', :$message, :$level, :$user is cookie, :$token is cookie {
      if $message {
        redirect :see-other, "{sparky-http-root()}/builds_latest?message=$message&level={$level||''}";
      } else {
        redirect :see-other, "{sparky-http-root()}/builds_latest";
      }
  }

  # project list

  get -> 'projects', :$message, :$level, :$user is cookie, :$token is cookie {
  
    my @projects = Array.new;

    my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

    for dir($root) -> $dir {

      next if "$dir".IO ~~ :f;
      next if $dir.basename eq '.git';
      next if $dir.basename eq '.reports';
      next if $dir.basename eq 'db.sqlite3-journal';
      next unless "$dir/sparrowfile".IO ~~ :f;
      next unless "$dir/sparky.yaml".IO ~~ :f;

      my $project = $dir.IO.basename;
      my %project-conf;
      my $error;

      if "$root/$project/sparky.yaml".IO ~~ :f {

        my $project-conf-str = "$root/$project/sparky.yaml".IO.slurp; 

        try { %project-conf = load-yaml($project-conf-str) };

        if $! { 
          $error = $!;
          say "project/$project: error parsing $root/$project/sparky.yaml";
          say $error;
        }

      }

      my $sth = $dbh.prepare("SELECT max(id) as last_build_id FROM builds where project = '{$project}'");

      $sth.execute();

      my @r = $sth.allrows(:array-of-hash);

      $sth.finish;

      my $last_build_id =  @r[0]<last_build_id>;

      unless $last_build_id {

        push @projects, %(
          project       => $project,
          state         => -2, # never started
          dt            => "N/A",
          last_build_id => "",
          allow-manual-run => %project-conf<allow_manual_run> || False,
          disabled => %project-conf<disabled> || False,
        );
        next;
      }

      $sth = $dbh.prepare("SELECT state, description, dt FROM builds where id = {$last_build_id}");

      $sth.execute();

      @r = $sth.allrows(:array-of-hash);

      $sth.finish;

      my $state = @r[0]<state>;

      my $dt = @r[0]<dt>;

      my $description = @r[0]<description>;

      #my $dt-human = denominate( DateTime.now - DateTime.new("{$dt}")) ~ " ago";

      my $dt-human = $dt;

      push @projects, %(
        project       => $project,
        last_build_id => $last_build_id,
        state         => $state,
        dt            => $dt-human,
        description   => $description,
      );

    }

    $dbh.dispose;

    my @q = find-triggers($root);
    my $st = qx[uptime].chomp.subst(/.* "load"/,"load");
    my $core = qx[nproc --all].chomp;

    template 'templates/projects.crotmp', {
      state => $st,
      core => $core,
      queue => @q.elems,
      user => $user,
      http-root => sparky-http-root(),
      css => css(), 
      navbar => navbar($user, $token), 
      projects => @projects.sort(*.<project>),
      message => $message || "",
      level => $level || "",
    }
  
  }
  
  # recent builds

  get -> 'livebuilds' {
    web-socket -> $incoming {
      supply {
        whenever $incoming -> $message {
          my $dbh = $pool ?? $pool.get-connection() !! get-dbh();
          my $done = False;
          my %stat; my $changed = False; my $msg;
          while True  {
            my $sth = $dbh.prepare(q:to/STATEMENT/);
                SELECT * FROM builds order by id desc limit 10
            STATEMENT
            $sth.execute();
            my @rows = $sth.allrows(:array-of-hash);
            $sth.finish;
            my @builds;
            for @rows -> $b {
              my %b = $b;
              %b<data> = [];
              %b<dt_ago> = time-ago(%b<dt>);
              my @data = "$reports-dir/{$b<project>}/build-{$b<id>}.txt".IO.lines.tail(3);
              for @data -> $l {
                my $msg = "{$l}";
                if sparky-api-token() {
                  $msg.=subst(sparky-api-token(),"*******",:g);
                }
                %b<data>.push($msg);
              }
              push @builds, %b;
              $msg = to-json(@builds);
            }
            say "livebuilds, emit: {@builds.elems} items";
            emit($msg);
            sleep(10);
          }
          $dbh.dispose; 
        }
      }
    }
  }

  get -> 'builds', :$user is cookie, :$token is cookie, :$build_new_since? is cookie {

    my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

    my $sth = $dbh.prepare(q:to/STATEMENT/);
        SELECT * FROM builds order by id desc limit 500
    STATEMENT

    $sth.execute();

    my @rows = $sth.allrows(:array-of-hash);

    $sth.finish;

    $dbh.dispose;

    #say @rows.perl;
  
    my @builds;

    for @rows -> $i {
      $i<dt_ago> = time-ago($i<dt>);
      push @builds, $i;
    }

    template 'templates/builds.crotmp', {

      css => css(), 
      navbar => navbar($user,$token),
      http-root => sparky-http-root(),
      builds => @builds,
      build_new_since => $build_new_since || 0,

    }
 
  }

  get -> 'builds_latest', :$message, :$level, :$user is cookie, :$token is cookie, :$build_new_since? is cookie {
  
    template 'templates/builds_latest.crotmp', {
      css => css(), 
      navbar => navbar($user,$token),
      http-root => sparky-http-root(),
      message => $message || "",
      level => $level || "",
    }
 
  }

  # project recent builds
  get -> 'project', $project, 'builds', :$user is cookie, :$token is cookie {

    my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

    my $sth = $dbh.prepare(qq:to/STATEMENT/);
        SELECT * FROM builds where project = '{$project}' order by id desc limit 500
    STATEMENT

    $sth.execute();

    my @rows = $sth.allrows(:array-of-hash);

    $sth.finish;

    $dbh.dispose;

    #say @rows.perl;
  
    template 'templates/builds.crotmp', {

      css => css(), 
      navbar => navbar($user,$token),
      http-root => sparky-http-root(),
      builds => @rows,

    }
 
  }

  post -> 'queue', $project, $file, "close", :$user is cookie, :$token is cookie {

    my $message; my $level;

    if check-user($user, $token) {
      remove-from-queue($project, $file);
      $message = "job: $project/$file removed from queue";
      $level = "info";
    } else {
      $message = "unauthorized";
      $level = "error";
    }

    my @jobs = find-triggers($root);

    template 'templates/queue.crotmp', {
      css => css(),
      navbar => navbar($user,$token),
      builds => @jobs,
      message => $message,
      level => $level,
      count => elems(@jobs),
    }
  }

  get -> 'queue', :$message?, :$level?, :$user is cookie, :$token is cookie {

    my @jobs = find-triggers($root);

    template 'templates/queue.crotmp', {
      css => css(),
      navbar => navbar($user,$token),
      builds => @jobs,
      message => $message,
      level => $level || "info",
      count => elems(@jobs),
    }
  }

  get -> 'livequeue' {

    web-socket -> $incoming {
      supply {
        whenever $incoming -> $message {
          my $done = False;
          while True {
            my @q = find-triggers($root);
            my $st = qx[uptime].chomp.subst(/.* "load"/,"load");
            my $core = qx[nproc --all].chomp;
            emit "$st | $core cpu cores | {@q.elems} builds in queue";
            sleep(10);
          }
          if $done {
            done
          }     
        }
      }
    }
  }

  get -> 'badge', $project {

    my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

    my $sth = $dbh.prepare("SELECT max(id) as last_build_id FROM builds where project = '{$project}'");
    $sth.execute();
    my @r = $sth.allrows(:array-of-hash);
    $sth.finish;
    my $last_build_id =  @r[0]<last_build_id>;
    my $state = -2;

    if ($last_build_id) {
      $sth = $dbh.prepare("SELECT state FROM builds where id = {$last_build_id}");
      $sth.execute();
      @r = $sth.allrows(:array-of-hash);
      $sth.finish;
      $state = @r[0]<state>;
    }

    $dbh.dispose;

    if $state == -1 {
      #redirect :permanent, '/icons/build-fail.png';
      redirect :see-other, 'https://img.shields.io/static/v1?label=Sparky&message=Build+|+FAIL&color=red'
    }

    if $state == -11 {
      #redirect :permanent, '/icons/build-fail.png';
      redirect :see-other, 'https://img.shields.io/static/v1?label=Sparky&message=Build+|+TERM&color=red'
    }

    if $state == 1 {
      #redirect :permanent, '/icons/build-pass.png';
      redirect :see-other, 'https://img.shields.io/static/v1?label=Sparky&message=Build+|+OK&color=green'
    }

    if $state == 0 {
      #redirect :permanent, '/icons/build-run.png';
      redirect :see-other, 'https://img.shields.io/static/v1?label=Sparky&message=Build+|+Run&color=yellow'
    }

    if $state == -2 {
      #redirect :permanent, '/icons/build-na.png';
      redirect :see-other, 'https://img.shields.io/static/v1?label=Sparky&message=Build+|+UNKOWN&color=gray'
    }

  }

  get -> 'icons', *@path {

    cache-control :public, :max-age(3000);

    static 'icons', @path;

  }

  get -> 'report_jid', $project, $key {

     my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

      my $sth = $dbh.prepare("SELECT id FROM builds where job_id = \"{$key}\"");

      $sth.execute();

      my @r = $sth.allrows(:array-of-hash);

      if @r {
        my $build_id = @r[0]<id>;
        redirect :see-other, "{sparky-http-root()}/report/$project/$build_id";
      } else {
        not-found();
      }

  }

  get -> 'report', $project, $build_id, :$user is cookie, :$token is cookie {

    if "$reports-dir/$project/build-$build_id.txt".IO ~~ :f {

      my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

      my $sth = $dbh.prepare("SELECT state, description, dt, job_id FROM builds where id = {$build_id}");

      $sth.execute();

      my @r = $sth.allrows(:array-of-hash);

      my $state = @r[0]<state>;

      my $dt = @r[0]<dt>;

      my $description = @r[0]<description>;

      my $key = @r[0]<job_id>;

      $sth.finish;

      $dbh.dispose;

      my $data = "$reports-dir/$project/build-$build_id.txt".IO.slurp;
      my $sys-report;
      
      if "$reports-dir/$project/build-$build_id.syslog".IO ~~ :f {
        $sys-report = "$reports-dir/$project/build-$build_id.syslog".IO.slurp;
      }

      if sparky-api-token() {

        $data.=subst(sparky-api-token(),"*******",:g);
      
      }

      my $files-dir = get-job-dir($project, $key);
      say "report for build_id: {$build_id} load arifacts from $files-dir ...";
      my $artifacts = [];

      if $files-dir.IO ~~ :d {
        for dir($files-dir, test => { "{$files-dir}/$_".IO.f }) -> $a {
          say "report for build_id: {$build_id} add artifact {$a.basename} {$a.s} bytes";
          $artifacts.push: %( 
            name => $a.basename, 
            size => (
              ($a.s <= 1024 ) ?? 
              (sprintf "%s B", $a.s) !!
              (sprintf "%.2f KB", $a.s/1024)
            ), 
          );
        }
      }

      my $rdata = "$reports-dir/$project/build-$build_id.txt".IO ~~ :f ?? 
        "$reports-dir/$project/build-$build_id.txt".IO.
        slurp().
        split("\n").
        tail(10).
        join("\n") !! "";

      if sparky-api-token() && $rdata {
        $rdata.=subst(sparky-api-token(),"*******",:g)
      }

      template 'templates/report2.crotmp', {
        css => css(), 
        navbar => navbar($user,$token), 
        http-root => sparky-http-root(),
        sparky-tcp-port => sparky-tcp-port(),
        project => $project,
        build_id => $build_id,
        job_id => "{$key}",
        artifacts => $artifacts.sort({.<name>}),
        sys-report => $sys-report, 
        dt => $dt, 
        description => $description, 
        data => $data,
        rd => $rdata,
      }

    } else {
      not-found();
    }
  
  }

  get -> 'status', $project, $key {

    if trigger-exists($root,$project,$key) {
      content 'text/plain', "-2" 
    } elsif job-state-exists($root,$project,$key) { 
      # get state from file cache if cache exists
      content 'text/plain', "{job-state($root,$project,$key)}"
    } else {

      my $dbh = $pool ?? $pool.get-connection() !! get-dbh();
  
      my $sth = $dbh.prepare("SELECT state, description, dt FROM builds where project = '{$project}' and job_id = '{$key}'");

      $sth.execute();

      my @r = $sth.allrows(:array-of-hash);

      my $state = @r[0]<state>;

      $sth.finish;

      $dbh.dispose;

      if $state.defined {
        content 'text/plain', "$state"
      } else {
        not-found();
      }
    }
  }
  
  get -> 'livestatus', $project, $key {

    my $done = False;
    web-socket -> $incoming {
      supply {
        whenever $incoming -> $message {
          $done = False;
          while True {
            if trigger-exists($root,$project,$key) {
              emit "[{DateTime.now(formatter => { sprintf "%02d:%02d:%02d", .hour, .minute, .second })}] - build in queue";
              sleep(1);
            } else {
                sleep(5);
                my $dbh = $pool ?? $pool.get-connection() !! get-dbh();
                my $sth = $dbh.prepare("SELECT state, id FROM builds where project = '{$project}' and job_id = '{$key}'");
                $sth.execute();
                my @r = $sth.allrows(:array-of-hash);
                my $build_id = @r[0]<id>;
                $sth.finish;
                $dbh.dispose;
                if $build_id {
                  say "ws - build has started, build_id: {$build_id}";
                  emit "[{DateTime.now(formatter => { sprintf "%02d:%02d:%02d", .hour, .minute, .second })}] - \&nbsp; <a href=\"{sparky-http-root()}/report/{$project}/{$build_id}\">build_id: {$build_id} has started</a>";
                  $done = True;
                  last();
                }
              }
            } # end if
          } # end while
          if $done {
            # emit "[{DateTime.now(formatter => { sprintf "%02d:%02d:%02d", .hour, .minute, .second })}] ---";
            done 
          }          
      }
    }
  }

  get -> 'report', 'raw', $project, $key {

    if trigger-exists($root,$project,$key) {
       content 'text/plain', "build is queued, wait till it gets run\n"
    } else {

      my $dbh = $pool ?? $pool.get-connection() !! get-dbh();

      my $sth = $dbh.prepare("SELECT id FROM builds where project = '{$project}' and job_id = '{$key}'");

      $sth.execute();

      my @r = $sth.allrows(:array-of-hash);

      my $build_id = @r[0]<id>;

      $sth.finish;

      $dbh.dispose;

      if $build_id.defined {

        my $data = "$reports-dir/$project/build-$build_id.txt".IO.slurp;

        if sparky-api-token() {

          $data.=subst(sparky-api-token(),"*******",:g);
      
        }
        content 'text/plain', $data;
      } else {
        not-found();
      }
    }
  }

  get -> 'trigger', $project, $key, :$token? is header {

    if sparky-api-token() and ( ! $token || (sparky-api-token() ne $token) ) {

      forbidden("text/plain","bad token");
  
    } elsif "$root/$project/.triggers/$key".IO ~~ :f  {

        my $data = "$root/$project/.triggers/$key".IO.slurp;

        content 'text/plain', $data;

    } elsif "$root/../work/$project/.triggers/$key".IO ~~ :f  {

        my $data = "$root/../work/$project/.triggers/$key".IO.slurp;

        content 'text/plain', $data;

     } else {
       not-found();
    }

  }

  get -> 'project', $project, :$user is cookie, :$token is cookie {
    if "$root/$project/sparrowfile".IO ~~ :f {
      my $project-conf-str; 
      my %project-conf;
      my $error;

      if "$root/$project/sparky.yaml".IO ~~ :f {

        $project-conf-str = "$root/$project/sparky.yaml".IO.slurp; 

        try { %project-conf = load-yaml($project-conf-str) };

        if $! { 
          $error = $!;
          say "project/$project: error parsing $root/$project/sparky.yaml";
          say $error;
        }

      }

      template 'templates/project.crotmp', {
        http-root => sparky-http-root(),
        css =>css(), 
        navbar => navbar($user, $token), 
        project => $project, 
        allow-manual-run => %project-conf<allow_manual_run> || False,
        disabled => %project-conf<disabled> || False,
        project-conf-str => $project-conf-str || "configuration not found", 
        scenario-code => "$root/$project/sparrowfile".IO ~~ :e ?? "$root/$project/sparrowfile".IO.slurp !! "scenario not found", 
        error => $error
      }
    } else {
      not-found();
    }
  }

  get -> 'build', 'project', $project, :$group?, :$user is cookie, :$token is cookie  {

    if check-user($user, $token, $project) {

      my %project-conf = %();
      my %shared-vars = %();
      my %host-vars = %();

      if "$root/$project/sparrowfile".IO ~~ :f {
        my $project-conf-str; 
        my %project-conf;
        my $error;

        if "$root/$project/sparky.yaml".IO ~~ :f {

          say "project/$project: load sparky.yaml";
          $project-conf-str = "$root/$project/sparky.yaml".IO.slurp; 

          try { %project-conf = load-yaml($project-conf-str) };

          if $! {
            $error = $!;
            say "project/$project: error parsing $root/$project/sparky.yaml";
            say $error;
          }

        }

        if "$root/../templates/vars.yaml".IO ~~ :f {

          say "templates: load shared vars from vars.yaml";

          try { %shared-vars = load-yaml("$root/../templates/vars.yaml".IO.slurp) };

          if $! {
            $error ~= $!;
            say "project/$project: error parsing $root/../templates/var.yaml";
            say $error;
          }

        }

        if "$root/../templates/hosts/{hostname()}/vars.yaml".IO ~~ :f {

          say "templates: load host vars from {hostname()}/vars.yaml";

          try { %host-vars = load-yaml("$root/../templates/hosts/{hostname()}/vars.yaml".IO.slurp) };

          if $! {
            $error ~= $!;
            say "project/$project: error parsing $root/../templates/hosts/{hostname()}/vars.yaml";
            say $error;
          }

        }

        my @vars;

        for (%project-conf<vars><> || []) -> $v {
        
          my $pass = False;

          if ($group) {
            for ($v<group>||[])<> -> $i {
              if $i eq $group {
                $pass = True;
                last;
              }
            }
          } else {
            $pass = True
          }

        if $pass {
          say "{$v<name>} is added to final vars";
        } else {
          next;
          say "{$v<name>} is filtered out from final vars";
        }

        @vars.push($v);

        if $v<default> {
          for $v<default> ~~ m:global/"%" (\S+?) "%"/ -> $c {
            my $var_id = $c[0].Str;
            # apply vars from host vars first
            my $host-var = get-template-var(%host-vars<vars>,$var_id);
            if defined($host-var) {
              if $host-var.isa(Str) or $host-var.isa(Rat) or $host-var.isa(Int) or $host-var.isa(Bool) {
                $v<default>.=subst("%{$var_id}%",$host-var,:g);
              } else {
                $v<default> = $host-var;
              }
              say "project/$project: name={$v<name>} default -> insert %{$var_id}% from host vars";
              next;
            }
            my $shared-var = get-template-var(%shared-vars<vars>,$var_id);
            if defined($shared-var) {
              if $shared-var.isa(Str) or $shared-var.isa(Rat) or $shared-var.isa(Int) or $shared-var.isa(Bool)  {
                $v<default>.=subst("%{$var_id}%",$shared-var,:g);
              } else {
                $v<default> = $shared-var;
              }
              say "project/$project: name={$v<name>} default -> insert %{$var_id}% from shared vars";
            } else {
              if $v<fallback>:exists {
                say "project/$project: name={$v<name>} default -> insert %{$var_id}% from fallback";
                $v<default> = $v<fallback>;
              } else {
                say "project/$project: name={$v<name>} default -> %{$var_id}% not set!";
              }
            }
          }
        }

        if $v<value> && $v<value>.isa(Str) {
          for $v<value> ~~ m:global/"%" (\S+?) "%"/ -> $c {
            my $var_id = $c[0].Str;
            # apply vars from host vars first
            my $host-var = get-template-var(%host-vars<vars>,$var_id);
            if defined($host-var) {
              if $host-var.isa(Str) or $host-var.isa(Rat) or $host-var.isa(Int)  {
                $v<value>.=subst("%{$var_id}%",$host-var,:g);
              } else {
                $v<value> = $host-var;
              }
              say "project/$project: name={$v<name>} value -> insert %{$var_id}% from host vars";
              next;
            }
            my $shared-var = get-template-var(%shared-vars<vars>,$var_id);
            if defined($shared-var) {
              if $shared-var.isa(Str) or $shared-var.isa(Rat) or $shared-var.isa(Int) or $shared-var.isa(Bool) {
                $v<value>.=subst("%{$var_id}%",$shared-var,:g);
              } else {
                $v<value> = $shared-var;
              }
              say "project/$project: name={$v<name>} value -> insert %{$var_id}% from shared vars";
            } else {
              if $v<fallback>:exists {
                say "project/$project: name={$v<name>} value -> insert %{$var_id}% from fallback";
                $v<value> = $v<fallback>;
              } else {
                say "project/$project: name={$v<name>} value -> %{$var_id}% not set!";
              }
            }
          }
        }
        if $v<values> && $v<values>.isa(Str)   {
          for $v<values> ~~ m:global/"%" (\S+?) "%"/ -> $c {
            my $var_id = $c[0].Str;
            # apply vars from host vars first
            my $host-var = get-template-var(%host-vars<vars>,$var_id);
            if defined($host-var) {
              if $host-var.isa(Str) or $host-var.isa(Rat) or $host-var.isa(Int) or $host-var.isa(Bool) {
                $v<values>.=subst("%{$var_id}%",$host-var,:g);
              } else {
                $v<values> = $host-var.isa(List) ?? $host-var.sort !! $host-var;
              }
              say "project/$project:  name={$v<name>} values - insert %{$var_id}% from host vars";
              next;
            }
            my $shared-var = get-template-var(%shared-vars<vars>,$var_id);
            if defined($shared-var) {
              if $shared-var.isa(Str) or $shared-var.isa(Rat) or $shared-var.isa(Int) or $shared-var.isa(Bool) {
                $v<values>.=subst("%{$var_id}%",$shared-var,:g);
              } else {
                $v<values> = $shared-var.isa(List) ?? $shared-var.sort !! $shared-var;
              }
              say "project/$project:  name={$v<name>} values - insert %{$var_id}% from shared vars";
            } else {
              if $v<fallback>:exists {
                say "project/$project: name={$v<name>} values -> insert %{$var_id}% from fallback";
                $v<values> = $v<fallback>;
              } else {
                say "project/$project: name={$v<name>} values -> %{$var_id}% not set!";
              }
            }
          }
        }

      } # if "$root/$project/sparrowfile".IO ~~ :f {

      template 'templates/build.crotmp', %(
        http-root => sparky-http-root(),
        sparky-tcp-port => sparky-tcp-port(),
        group_vars => $group ?? [] !!  %project-conf<group_vars> || [],
        render-vars => $group ?? True !! (%project-conf<group_vars> ?? False !! True),
        css =>css(), 
        navbar => navbar($user, $token), 
        project => $project, 
        allow-manual-run => %project-conf<allow_manual_run> || False,
        disabled => %project-conf<disabled> || False,
        project-conf-str => $project-conf-str || "configuration not found",
        project-conf => %project-conf || {},
        vars => @vars,
        scenario-code => "$root/$project/sparrowfile".IO ~~ :e ?? "$root/$project/sparrowfile".IO.slurp !! "scenario not found", 
        error => $error
      );
    } else {
      not-found();
    }

    } else {

      redirect :see-other, "{sparky-http-root()}/?message=unauthorized&level=error";

    }

  }
  
  get -> 'about' {
  
    template 'templates/about.crotmp', {
      css => css(), 
      navbar => navbar(), 
      data => parse-markdown("README.md".IO.slurp).to_html,
    }

  }

  #
  # Authentication methods
  #
  
  get -> 'login' {
    if sparky-auth()<default> {
      say "auth: default is enabled, redirect to internal endpoint ...";
      redirect :see-other, "/default_login";
    } else {
      say "auth: request user identity using {sparky-auth()<provider_url>}/authorize ...";
      redirect :see-other,
        "{sparky-auth()<provider_url>}/authorize?" ~
        "client_id={sparky-auth()<client_id>}&" ~
        "redirect_uri={sparky-auth()<redirect_url>}&" ~
        "response_type=code&" ~
        "scope={sparky-auth()<scope>}&" ~
        "state={sparky-auth()<state>}&"
    }
  }

  get -> 'default_login', :$message, :$level {
    template 'templates/default_login.crotmp', {
      http-root => sparky-http-root(),
      css =>css(), 
      navbar => navbar(Nil, Nil), 
      message => "$message",
      level => "$level"
    }
  }

  post -> 'default_login' {

    my $logged = False;
    my $user_login;

    request-body  -> (:$login, :$password) {
      if sparky-auth()<users> {
        my $md5 = qqx[echo $password | md5sum -].chomp.split(/\s+/).head;
        say "default login protocol: try login: $login, password: $md5";
        #say sparky-auth().perl;
        for sparky-auth()<users><> -> $u {
          #say $u.perl;
          if $u<login> eq $login && $u<password> eq $md5 {
            $logged = True; $user_login = $login; last;
          }
        }
      }
    }

    if $logged {

      say "default login protocol: set user login to {$user_login}";

      my $date = DateTime.now.later(years => 100);

      set-cookie 'user', $user_login, http-only => True, expires => $date;

      set-cookie 'token', user-create-account($user_login,{}), http-only => True, expires => $date;

      redirect :see-other, "{sparky-http-root()}/?message=user [{$user_login}] logged in&level=info";

    } else {
      redirect :see-other, "/default_login?message=bad login&level=error";
    }

  }

  get -> 'logout', :$user is cookie, :$token is cookie {

    set-cookie 'user', Nil;
    set-cookie 'token', Nil;

    if ( $user && $token && "{cache-root()}/users/{$user}/tokens/{$token}".IO ~~ :e ) {

      unlink "{cache-root()}/users/{$user}/tokens/{$token}";
      say "unlink user token - {cache-root()}/users/{$user}/tokens/{$token}";

      if ( $user && $token && "{cache-root()}/users/{$user}/meta.json".IO ~~ :e ) {

        unlink "{cache-root()}/users/{$user}/meta.json";
        say "unlink user meta - {cache-root()}/users/{$user}/meta.json";

      }

    }
    redirect :see-other, "{sparky-http-root()}/?message=user logged out&level=info";

  } 

  # see https://www.hibit.dev/posts/53/gitlab-oauth20-access-for-web-application

  get -> 'oauth2', :$state, :$code {

      say "auth: request oauth token using {sparky-auth()<provider_url>}/token ...";
      say "auth: state: $state code $code";
      # die "";

      my $id_tmp = "{('a' .. 'z').pick(20).join('')}.{$*PID}";

      mkdir "{cache-root()}/users/";

      shell qq:to /CURL/;
      set -x
      curl -X POST {sparky-auth()<provider_url>}/token \\
      -d client_id={sparky-auth()<client_id>} \\
      -d client_secret={sparky-auth()<client_secret>} \\
      -d code=$code \\
      -d grant_type=authorization_code \\
      -d redirect_uri={sparky-auth()<redirect_url>} \\
      -f -L -s -o {cache-root()}/users/token_{$id_tmp}.json
      CURL

      my $data = "{cache-root()}/users/token_{$id_tmp}.json".IO.slurp;

      my %data = from-json($data);

      unlink "{cache-root()}/users/token_{$id_tmp}.json";

      #say "response recieved - {%data.perl} ... ";

      if %data<access_token>:exists {

        say "auth: token recieved - {%data<access_token>} ... ";

        say "auth: request user data using {sparky-auth()<user_api>} ...";

        $id_tmp = "{('a' .. 'z').pick(20).join('')}.{$*PID}";

        shell qq:to /CURL/;
        curl -H "Authorization: Bearer {%data<access_token>}" \\
        {sparky-auth()<user_api>} \\
        -f -L -s -o {cache-root()}/users/user_{$id_tmp}.json
        CURL

        my $data2 = "{cache-root()}/users/user_{$id_tmp}.json".IO.slurp;

        say "auth: use data recieved - {$data2}";
  
        my %data2 = from-json($data2);

        unlink "{cache-root()}/users/user_{$id_tmp}.json";

        say "auth: {%data2.perl}";

        %data2<login> = %data2<username>;

        say "oauth2 protocol: set user login to {%data2<username>}";

        my $date = DateTime.now.later(years => 100);

        set-cookie 'user', %data2<login>, http-only => True, expires => $date;

        set-cookie 'token', user-create-account(%data2<login>,%data2), http-only => True, expires => $date;

        redirect :see-other, "{sparky-http-root()}/?message=user [{%data2<name>}] logged in&level=info";

      } else {

        redirect :see-other, "{sparky-http-root()}/?message=issues with login&level=info";

      }
      
  }

  #
  # End of Authentication methods
  #

  #
  # Static files methods
  #

  get -> 'js', *@path {
    cache-control :public, :max-age(300);
    static 'js', @path;
  }

  get -> 'css', *@path {
    cache-control :public, :max-age(10);
    static 'css', @path;
  }

  #
  # End of Static files methods
  #

}

}

my $pool;

if get-database-engine() ne "sqlite" {

    my %conf = get-sparky-conf();
    my %connection-parameters = 
        host      => %conf<database><host>,
        port      => %conf<database><port>,
        database  => %conf<database><name>,
        user      => %conf<database><user>,
        password  => %conf<database><pass>;

    my $pool = DBIish::Pool.new(
      driver => get-database-engine(), 
      max-connections => 50, 
      max-idle-duration => Duration.new(60),
      min-spare-connections => 3,  
      initial-size => 5, 
      |%connection-parameters
    );

}

my $application = create-cro-app($pool);

(.out-buffer = False for $*OUT, $*ERR;);

my $port = sparky-tcp-port();

my $host = sparky-host();

say "run sparky web ui on host: {$host}, port: {$port} ...";

my Cro::Service $service;

if sparky-use-tls() {

  say "use tls mode ...";

  my %tls = sparky-tls-settings();

  say "load tls settings: ", %tls.perl;

  $service = Cro::HTTP::Server.new: :$host, :$port, :$application, :%tls;

} else {

  $service = Cro::HTTP::Server.new: :$host, :$port, :$application;
}

$service.start;

react whenever signal(SIGINT) {
    $service.stop;
    exit;
}
