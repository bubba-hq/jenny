-- The showtimes of a cinema read in posts are composed of all the posts read,
-- and not only of the last one. The Cinema do Centro publishes a weekly post
-- and also a post for a single day, and replacing the whole showtimes with the
-- latter erased the other days of the former, still valid. Each day now takes
-- the sessions of the most recently published post that covers it, and a
-- reading may bring several posts (BUB-178).

-- The posts each reading read, as the source published them. The showtimes
-- keep the movies and the sessions as the post brought them, so a later
-- composition also takes the resolutions made since then. A post read before
-- the post period existed has none, and covers only the days of its sessions.
-- The source of a post is the source of its reading.
create table public.read_posts (
  id bigint generated always as identity primary key,
  reading_id uuid not null references public.readings,
  url text not null check (btrim(url) <> ''),
  published_at timestamptz not null,
  first_day date,
  last_day date,
  showtimes jsonb not null check (jsonb_typeof(showtimes) = 'object'),
  unique (reading_id, url),
  constraint read_posts_period_is_complete check (
    (first_day is null) = (last_day is null) and first_day <= last_day
  )
);

alter table public.read_posts enable row level security;
revoke all on public.read_posts from anon, authenticated;

-- The posts behind the showtimes of each successful reading: the ones read
-- until then whose period ends on its day or later.
create table public.reading_showtimes_posts (
  reading_id uuid not null references public.readings,
  read_post_id bigint not null references public.read_posts,
  primary key (reading_id, read_post_id)
);

create index reading_showtimes_posts_read_post_id_idx
  on public.reading_showtimes_posts (read_post_id);

alter table public.reading_showtimes_posts enable row level security;
revoke all on public.reading_showtimes_posts from anon, authenticated;

-- The posts recorded in the readings move to the new tables. Each successful
-- reading so far came from a single post, its own or the one it reused.
insert into public.read_posts (reading_id, url, published_at, first_day, last_day, showtimes)
select id, post_url, post_published_at, post_first_day, post_last_day, post_showtimes
from public.readings
where post_url is not null
order by finished_at;

insert into public.reading_showtimes_posts (reading_id, read_post_id)
select reading.id, read_post.id
from public.readings as reading
join public.read_posts as read_post
  on read_post.reading_id = coalesce(reading.reused_reading_id, reading.id)
where reading.status = 'success';

drop function private.current_post_period(bigint, timestamptz);
drop function private.last_read_post(bigint, timestamptz);

-- The constraints and the indexes of these columns go with them.
alter table public.readings
  drop column post_url,
  drop column post_published_at,
  drop column post_first_day,
  drop column post_last_day,
  drop column post_showtimes,
  drop column reused_reading_id;

-- The cinema's most recently published post among the ones read up to the
-- given time, in any of its readings that finished, with the source type of
-- the reading. The collection opens only the posts published after it.
create function private.last_read_post(chosen_cinema_id bigint, read_by timestamptz)
returns table (source_type public.source_type, url text, published_at timestamptz)
language sql
stable
set search_path = ''
as $$
  select source.type, post.url, post.published_at
  from public.read_posts as post
  join public.readings as reading on reading.id = post.reading_id
  join public.sources as source on source.id = reading.source_id
  where reading.cinema_id = chosen_cinema_id
    and reading.finished_at <= read_by
  order by post.published_at desc, reading.finished_at desc, post.id desc
  limit 1;
$$;

-- The posts a reading brings, each with the path of its movies and sessions
-- in the request: a single one, with the movies and the sessions of the
-- reading, or a list, each with its own.
create function private.posts_in_reading(reading jsonb)
returns table (
  path text,
  url text,
  published_at timestamptz,
  first_day date,
  last_day date,
  showtimes jsonb
)
language sql
stable
set search_path = ''
as $$
  select brought.path,
    brought.post ->> 'url',
    (brought.post ->> 'published_at')::timestamptz,
    (brought.post #>> '{period,first_day}')::date,
    (brought.post #>> '{period,last_day}')::date,
    jsonb_build_object(
      'movies', brought.showtimes -> 'movies',
      'sessions', brought.showtimes -> 'sessions'
    )
  from (
    select '/reading' as path, reading -> 'post' as post, reading as showtimes
    where reading ? 'post'
    union all
    select format('/reading/posts/%s', listed.position - 1), listed.value, listed.value
    from jsonb_array_elements(coalesce(reading -> 'posts', '[]')) with ordinality
      as listed (value, position)
  ) as brought;
$$;

-- The cinema's posts, the ones read up to the given time and the ones the
-- reading brings, from the most to the least recently published. A post read
-- again counts once, as last read. Between posts published at the same time,
-- the last one read comes first, whatever the order of the posts in a
-- reading. The path is null in a post already read, and the identifier, in
-- one the reading brings. covers_until is the last day of the period or, in a
-- post without one, of its sessions.
create function private.cinema_posts(chosen_cinema_id bigint, read_by timestamptz, reading jsonb)
returns table (
  recency bigint,
  read_post_id bigint,
  path text,
  url text,
  first_day date,
  last_day date,
  covers_until date,
  showtimes jsonb
)
language sql
stable
set search_path = ''
as $$
  select row_number() over (
      order by post.published_at desc, post.finished_at desc nulls first,
        post.read_post_id desc nulls first, post.url desc
    ),
    post.read_post_id,
    post.path,
    post.url,
    post.first_day,
    post.last_day,
    coalesce(post.last_day, (
      select max((session.value ->> 'starts_at')::timestamp)::date
      from jsonb_array_elements(post.showtimes -> 'sessions') as session (value)
    )),
    post.showtimes
  from (
    select distinct on (version.url) version.*
    from (
      select read_post.id as read_post_id, null::text as path, read_post.url,
        read_post.published_at, read_post.first_day, read_post.last_day, read_post.showtimes,
        finished.finished_at
      from public.read_posts as read_post
      join public.readings as finished on finished.id = read_post.reading_id
      where finished.cinema_id = chosen_cinema_id
        and finished.finished_at <= read_by
      union all
      select null, brought.path, brought.url, brought.published_at, brought.first_day,
        brought.last_day, brought.showtimes, null
      from private.posts_in_reading(cinema_posts.reading) as brought
    ) as version
    order by version.url, version.finished_at desc nulls first, version.read_post_id desc
  ) as post;
$$;

-- The posts that compose the cinema's showtimes today: the ones that cover
-- today or a later day, from the most to the least recently published.
create function private.composing_posts(
  chosen_cinema_id bigint,
  read_by timestamptz,
  reading jsonb,
  today date
)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'read_post_id', post.read_post_id,
      'path', post.path,
      'url', post.url,
      'first_day', post.first_day,
      'last_day', post.last_day,
      'movies', post.showtimes -> 'movies',
      'sessions', post.showtimes -> 'sessions'
    )
    order by post.recency
  ), '[]')
  from private.cinema_posts(chosen_cinema_id, read_by, composing_posts.reading) as post
  where post.covers_until >= today;
$$;

-- Whether the post covers the day: a day of its period or, in a post without
-- one, a day with sessions.
create function private.post_covers(post jsonb, day date)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when post -> 'last_day' = 'null'::jsonb then exists (
      select 1
      from jsonb_array_elements(post -> 'sessions') as session (value)
      where (session.value ->> 'starts_at')::timestamp::date = day
    )
    else day between (post ->> 'first_day')::date and (post ->> 'last_day')::date
  end;
$$;

-- The reading with the movies and the sessions of the posts that compose the
-- showtimes. Each day takes only the sessions of the most recently published
-- post that covers it, so the sessions of two posts never mix in a day, and a
-- time taken off the newest post leaves the day. Each post names its movies
-- with its own keys, so a key takes the position of its post. A movie carries
-- the post it comes from, with its path in the request, and the movies of a
-- post already read come only with their sessions.
create function private.with_composed_showtimes(reading jsonb, posts jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  with post as (
    select listed.value, listed.position
    from jsonb_array_elements(posts) with ordinality as listed (value, position)
  ),
  composed_session as (
    select post.position as post_position, listed.position,
      listed.value || jsonb_build_object(
        'movie_key', format('%s:%s', post.position, listed.value ->> 'movie_key')
      ) as value
    from post
    cross join lateral jsonb_array_elements(post.value -> 'sessions') with ordinality
      as listed (value, position)
    cross join lateral (select (listed.value ->> 'starts_at')::timestamp::date as day) as start
    where private.post_covers(post.value, start.day)
      and not exists (
        select 1
        from post as newer
        where newer.position < post.position and private.post_covers(newer.value, start.day)
      )
  ),
  composed_movie as (
    select post.position as post_position, listed.position,
      listed.value || jsonb_build_object(
        'key', format('%s:%s', post.position, listed.value ->> 'key'),
        'post', jsonb_build_object(
          'url', post.value -> 'url',
          'path', (post.value ->> 'path') || format('/movies/%s', listed.position - 1)
        )
      ) as value
    from post
    cross join lateral jsonb_array_elements(post.value -> 'movies') with ordinality
      as listed (value, position)
  )
  select reading || jsonb_build_object(
    'movies', (
      select coalesce(jsonb_agg(movie.value order by movie.post_position, movie.position), '[]')
      from composed_movie as movie
      where movie.value #>> '{post,path}' is not null
        or exists (
          select 1 from composed_session as session
          where session.value ->> 'movie_key' = movie.value ->> 'key'
        )
    ),
    'sessions', (
      select coalesce(
        jsonb_agg(session.value order by session.post_position, session.position),
        '[]'
      )
      from composed_session as session
    )
  );
$$;

-- Whether a post behind the showtimes of the reading has the day in its
-- period. A post without a period says nothing of a day without sessions.
create function private.showtimes_posts_cover(chosen_reading_id uuid, day date)
returns boolean
language sql
stable
set search_path = ''
as $$
  select exists (
    select 1
    from public.reading_showtimes_posts as composing
    join public.read_posts as post on post.id = composing.read_post_id
    where composing.reading_id = chosen_reading_id
      and day between post.first_day and post.last_day
  );
$$;

-- The last reading that set the cinema's showtimes, finished by the given
-- time: a successful one, which replaced them, or an outdated one, which
-- erased them. The other failures leave the showtimes as they were.
drop function private.last_showtimes_reading(bigint, timestamptz);
create function private.last_showtimes_reading(chosen_cinema_id bigint, finished_by timestamptz)
returns table (id uuid, status public.reading_status, failure_type public.reading_failure_type)
language sql
stable
set search_path = ''
as $$
  select reading.id, reading.status, reading.failure_type
  from public.readings as reading
  where reading.cinema_id = chosen_cinema_id
    and (reading.status = 'success' or reading.failure_type = 'outdated')
    and reading.finished_at <= finished_by
  order by reading.finished_at desc
  limit 1;
$$;

-- Records a reading of the reserved cinema. The reading follows the contract,
-- already checked by the ingestion. A successful reading replaces the
-- cinema's whole showtimes, and an outdated one erases them. In a source of
-- posts, those are the composed showtimes of all the posts read that cover
-- today or a later day, so a new post replaces only the days of its period,
-- and the reading is outdated only once no post read covers them. An error, an
-- incomplete reading or a retained reading keeps the showtimes of the last
-- successful reading whole, with no time limit, and the alert of the first
-- failure of the day says so. The movies it accepts enter the catalog, with
-- the source values, and the source tickets of its accepted sessions are
-- recorded before their prices. The session drop counts only the sessions of
-- the previous successful reading still in the window. A pending
-- identification alerts on its first appearance and on the first reading of
-- each day in which it still retains sessions, naming the proposed movie and
-- the top search result with their TMDB links. A movie without TMDB has its
-- sessions accepted and informs its first appearance in each cinema, once.
-- A movie identified by the movie video whose proposed movie coincides with
-- the top result of the search by the video's original title has its sessions
-- accepted, its source title becomes resolved in the cinema, and the alert
-- informs the movie chosen; a pending identification of it also names what the
-- video shows. The accepted sessions of a source title resolved since the
-- cinema's last reading count as released. Returns the result with the alerts
-- to send, or a refusal when the reservation does not allow it or the reading
-- does not fit the database.
create or replace function public.record_reading(
  reading_id uuid,
  collection_release text,
  reading jsonb,
  reference_time timestamptz default now()
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  target record;
  effective jsonb;
  issues jsonb;
  today date;
  last_status public.reading_status;
  last_finished_at timestamptz;
  keeps_success boolean;
  previous integer;
  previous_in_window boolean;
  entry record;
  pending record;
  known record;
  pending_reason text;
  pending_links text;
  proposed_movie jsonb;
  new_session_id bigint;
  reported text := record_reading.reading ->> 'status';
  reuses_post boolean := coalesce(record_reading.reading -> 'no_new_post' = 'true'::jsonb, false);
  posts jsonb;
  last_post_url text;
  last_period_end date;
  new_posts integer := 0;
  received integer;
  discarded integer := 0;
  closed_day integer := 0;
  closed_dates text;
  retained integer := 0;
  accepted integer := 0;
  released integer := 0;
  kept_dates date[] := '{}'::date[];
  failure public.reading_failure_type;
  failure_reason text;
  raised_alerts jsonb := '[]'::jsonb;
  identification_alerts jsonb := '[]'::jsonb;
  ticket_alerts jsonb := '[]'::jsonb;
  appearance record;
  without_tmdb_alerts jsonb := '[]'::jsonb;
  received_reading jsonb;
  identified record;
  chosen_title text;
  chosen_year integer;
  video_alerts jsonb := '[]'::jsonb;
begin
  select recorded.id, recorded.status, recorded.started_at, recorded.cinema_id, recorded.source_id,
    cinema.slug as cinema_slug, cinema.name as cinema_name, cinema.closed_weekdays,
    source.type::text as source_type, city.timezone
  into target
  from public.readings as recorded
  join public.cinemas as cinema on cinema.id = recorded.cinema_id
  join public.cities as city on city.id = cinema.city_id
  join public.sources as source on source.id = recorded.source_id
  where recorded.id = record_reading.reading_id
  for update of recorded;

  if not found then
    return jsonb_build_object('refusal', jsonb_build_object('code', 'unknown_reading'));
  end if;
  if target.status <> 'in_progress' then
    return jsonb_build_object('refusal', jsonb_build_object('code', 'reading_closed'));
  end if;
  if private.reservation_expires_at(target.started_at) <= record_reading.reference_time then
    update public.readings set status = 'abandoned' where id = target.id;
    return jsonb_build_object('refusal', jsonb_build_object('code', 'reservation_expired'));
  end if;

  today := (record_reading.reference_time at time zone target.timezone)::date;

  select count(*)::integer
  into new_posts
  from private.posts_in_reading(record_reading.reading);

  -- A successful reading of a source of posts, with or without new posts,
  -- carries the composed showtimes of the posts read before it started and
  -- of the ones it brings. In any other reading, posts is null.
  received_reading := record_reading.reading;
  if reuses_post or new_posts > 0 then
    posts := private.composing_posts(
      target.cinema_id,
      target.started_at,
      record_reading.reading,
      today
    );
    received_reading := private.with_composed_showtimes(record_reading.reading, posts);
  end if;

  if reuses_post then
    select last_post.url
    into last_post_url
    from private.last_read_post(target.cinema_id, target.started_at) as last_post;
  end if;

  effective := private.with_resolved_source_titles(
    private.with_video_identifications(received_reading),
    target.cinema_id
  );
  received := jsonb_array_length(effective -> 'sessions');

  -- An accepted movie the database does not know yet needs its titles from
  -- at least one of the reading's entries for it, and every image the reading
  -- cites must have been recorded. A failure reported by the Hermes accepts
  -- no movie.
  select coalesce(jsonb_agg(issue order by position), '[]')
  into issues
  from (
    select 0 as position, jsonb_build_object(
      'path', '/reading/cinema',
      'message', format('A reserva é do cinema %s.', target.cinema_slug)
    ) as issue
    where effective ->> 'cinema' is distinct from target.cinema_slug
    union all
    select 1, jsonb_build_object(
      'path', '/reading/source',
      'message', format('A fonte principal do cinema na reserva é %s.', target.source_type)
    )
    where effective ->> 'source' is distinct from target.source_type
    union all
    select 1 + listed.position, jsonb_build_object(
      'path', format('/reading/movies/%s/tmdb', listed.position - 1),
      'message', 'Um filme novo precisa do title e do original_title do TMDB.'
    )
    from jsonb_array_elements(effective -> 'movies') with ordinality as listed (value, position)
    where reported = 'ok'
      and jsonb_typeof(listed.value -> 'tmdb_id') = 'number'
      and listed.value -> 'tmdb_id' = listed.value -> 'tmdb_search_top_id'
      and not exists (
        select 1 from public.movies where tmdb_id = (listed.value ->> 'tmdb_id')::integer
      )
      and not exists (
        select 1
        from jsonb_array_elements(effective -> 'movies') as other (value)
        where other.value -> 'tmdb_id' = listed.value -> 'tmdb_id'
          and other.value #>> '{tmdb,title}' is not null
          and other.value #>> '{tmdb,original_title}' is not null
      )
  ) as found;

  if reported = 'ok' then
    issues := issues || private.unrecorded_images(effective);
  end if;

  -- The movies of the composed showtimes point to the post each one comes
  -- from. An issue in a movie of the request takes its path there. The movies
  -- of the posts already read are not in the request: one of them may still
  -- lack what TMDB brings, when a resolution chose a movie outside the catalog
  -- after the post was read, and only a new reading of the post brings it.
  if reuses_post and last_post_url is null then
    issues := issues || jsonb_build_array(jsonb_build_object(
      'path', '/reading/no_new_post',
      'message', 'O cinema não tem post lido para reaproveitar. Leia o post mais recente.'
    ));
  elsif posts is not null then
    select coalesce(jsonb_agg(located.issue order by located.position), '[]')
    into issues
    from (
      select listed.position,
        case
          when movie.post is null then listed.issue
          else listed.issue || jsonb_build_object(
            'path',
            (movie.post ->> 'path')
              || regexp_replace(listed.issue ->> 'path', '^/reading/movies/[0-9]+', '')
          )
        end as issue
      from jsonb_array_elements(issues) with ordinality as listed (issue, position)
      cross join lateral (
        select effective #> array[
          'movies',
          substring(listed.issue ->> 'path' from '^/reading/movies/([0-9]+)/'),
          'post'
        ] as post
      ) as movie
      where movie.post is null or movie.post ->> 'path' is not null
      union all
      select min(listed.position),
        jsonb_build_object(
          'path', case
            when reuses_post then '/reading/no_new_post'
            when record_reading.reading ? 'post' then '/reading/post'
            else '/reading/posts'
          end,
          'message', format(
            'A programação do %s, em %s, tem um filme que ainda não está no acervo e que ela não traz completo. Leia o post de novo.',
            case when movie.post ->> 'url' = last_post_url then 'último post lido' else 'post já lido' end,
            movie.post ->> 'url'
          )
        )
      from jsonb_array_elements(issues) with ordinality as listed (issue, position)
      cross join lateral (
        select effective #> array[
          'movies',
          substring(listed.issue ->> 'path' from '^/reading/movies/([0-9]+)/'),
          'post'
        ] as post
      ) as movie
      where movie.post is not null and movie.post ->> 'path' is null
      group by movie.post ->> 'url'
    ) as located;
  end if;

  if jsonb_array_length(issues) > 0 then
    return jsonb_build_object('refusal', jsonb_build_object('code', 'invalid_reading', 'issues', issues));
  end if;

  select last_reading.status, last_reading.finished_at
  into last_status, last_finished_at
  from private.last_finished_reading(target.cinema_id, target.started_at) as last_reading;

  -- The cinema's showtimes come from a successful reading unless the last
  -- reading that set them was outdated, or no reading ever set them.
  select showtimes_reading.status = 'success'
  into keeps_success
  from private.last_showtimes_reading(target.cinema_id, target.started_at) as showtimes_reading;
  keeps_success := coalesce(keeps_success, false);

  -- The previous reading is the last successful one that finished before this
  -- one started. Only its sessions still in the window count, unless it was
  -- recorded before the session dates were kept.
  select case
      when session_dates is null then sessions_accepted + sessions_retained
      else (
        select count(*)::integer
        from unnest(session_dates) as session_date
        where session_date between today and today + 6
      )
    end,
    session_dates is not null
  into previous, previous_in_window
  from public.readings
  where cinema_id = target.cinema_id
    and status = 'success'
    and finished_at <= target.started_at
  order by finished_at desc
  limit 1;

  if reported in ('error', 'incomplete') then
    failure := reported::public.reading_failure_type;
    failure_reason := effective ->> 'reason';
  else
    select count(*) filter (where outcome in ('outside_window', 'closed_day')),
      count(*) filter (where outcome = 'closed_day'),
      count(*) filter (where outcome = 'retained'),
      count(*) filter (where outcome = 'accepted')
    into discarded, closed_day, retained, accepted
    from private.reading_sessions(effective, today, target.closed_weekdays);

    select coalesce(array_agg(starts_at::date order by starts_at), '{}')
    into kept_dates
    from private.reading_sessions(effective, today, target.closed_weekdays)
    where outcome in ('accepted', 'retained');

    select string_agg(to_char(day, 'DD/MM'), ', ' order by day)
    into closed_dates
    from (
      select distinct starts_at::date as day
      from private.reading_sessions(effective, today, target.closed_weekdays)
      where outcome = 'closed_day'
    ) as closed;

    -- A reading of a source of posts is outdated only once no post read covers
    -- today or a later day, even without sessions from today on. The reason
    -- names the last period to end, among the posts the reading brings or,
    -- without a new post, among all the ones read. A post recorded without a
    -- period ends with its last session, and the reason says so.
    if posts is not null and jsonb_array_length(posts) = 0 then
      failure := 'outdated';

      select post.last_day
      into last_period_end
      from private.cinema_posts(target.cinema_id, target.started_at, record_reading.reading) as post
      where reuses_post or post.path is not null
      order by post.covers_until desc nulls last, post.recency
      limit 1;

      failure_reason := case
        when last_period_end is not null then format(
          'O período %s terminou em %s.',
          case
            when reuses_post then 'do último post lido'
            when new_posts > 1 then 'dos posts lidos'
            else 'do post lido'
          end,
          to_char(last_period_end, 'DD/MM')
        )
        when reuses_post then 'A programação do último post lido não tem mais nenhuma sessão '
          || 'de hoje em diante, e o cinema funciona em algum dia da janela.'
        else 'A leitura não trouxe nenhuma sessão de hoje em diante, '
          || 'e o cinema funciona em algum dia da janela.'
      end;
    elsif posts is null and accepted + retained = 0 and exists (
      select 1
      from generate_series(0, 6) as day
      where extract(isodow from today + day)::smallint <> all (target.closed_weekdays)
    ) then
      failure := 'outdated';
      failure_reason := 'A leitura não trouxe nenhuma sessão de hoje em diante, '
        || 'e o cinema funciona em algum dia da janela.';
    elsif accepted = 0 and retained > 0 then
      failure := 'retained';
      failure_reason := format(
        'Todas as sessões da leitura ficaram retidas por identificação pendente (%s)',
        private.counted(retained, 'sessão', 'sessões')
      );
    end if;

    -- Each source title with retained sessions is a pending identification,
    -- with the sessions of all its entries, which may come from several posts.
    -- A new one raises the alert, and so does the first appearance of a known
    -- one on a later day, in the city's time zone. Any other appearance only
    -- updates it.
    for pending in
      select distinct on (titles.normalized) titles.normalized, titles.movie,
        (sum(titles.retained) over (partition by titles.normalized))::integer as retained
      from (
        select private.normalized_source_title(listed.value ->> 'source_title') as normalized,
          listed.value as movie,
          (
            select count(*)
            from private.reading_sessions(effective, today, target.closed_weekdays) as listed_session
            where listed_session.outcome = 'retained'
              and listed_session.session ->> 'movie_key' = listed.value ->> 'key'
          )::integer as retained,
          listed.position
        from jsonb_array_elements(effective -> 'movies') with ordinality as listed (value, position)
      ) as titles
      where titles.retained > 0
      order by titles.normalized, titles.retained desc, titles.position
    loop
      pending_reason := case
        when pending.movie -> 'tmdb_search_top_id' = 'null'::jsonb then format(
          'O filme proposto é %s, mas a busca pelo título na fonte e pelo ano não trouxe resultado.',
          private.tmdb_movie_name(
            (pending.movie ->> 'tmdb_id')::integer,
            pending.movie ->> 'tmdb_title',
            (pending.movie ->> 'tmdb_year')::integer
          )
        )
        else format(
          'O filme proposto é %s, mas o primeiro resultado da busca pelo título na fonte e pelo ano é %s.',
          private.tmdb_movie_name(
            (pending.movie ->> 'tmdb_id')::integer,
            pending.movie ->> 'tmdb_title',
            (pending.movie ->> 'tmdb_year')::integer
          ),
          private.tmdb_movie_name(
            (pending.movie ->> 'tmdb_search_top_id')::integer,
            pending.movie ->> 'tmdb_search_top_title',
            (pending.movie ->> 'tmdb_search_top_year')::integer
          )
        )
      end;
      pending_links := E'\nFilme proposto: ' || private.tmdb_movie_url((pending.movie ->> 'tmdb_id')::integer)
        || coalesce(
          E'\nPrimeiro resultado: '
            || private.tmdb_movie_url((pending.movie ->> 'tmdb_search_top_id')::integer),
          ''
        );

      -- A proposal made by the movie video names what the video shows and
      -- the top result of the search by its original title.
      if pending.movie ? 'video_identification' then
        pending_reason := pending_reason || format(
          ' O filme foi proposto pelo vídeo do filme, com o título original "%s" e a direção de %s, mas o primeiro resultado da busca por esse título é %s.',
          pending.movie #>> '{video_identification,original_title}',
          (
            select string_agg(director.name, ', ' order by director.position)
            from jsonb_array_elements_text(pending.movie #> '{video_identification,directors}')
              with ordinality as director (name, position)
          ),
          private.tmdb_movie_name(
            (pending.movie #>> '{video_identification,tmdb_search_top_id}')::integer,
            null,
            null
          )
        );
        pending_links := pending_links
          || E'\nVídeo do filme: ' || (pending.movie #>> '{video_identification,post_url}')
          || E'\nPrimeiro resultado pelo vídeo: '
          || private.tmdb_movie_url((pending.movie #>> '{video_identification,tmdb_search_top_id}')::integer);
      end if;
      proposed_movie := jsonb_strip_nulls(jsonb_build_object(
        'tmdb_id', (pending.movie ->> 'tmdb_id')::integer,
        'title', pending.movie ->> 'tmdb_title',
        'year', (pending.movie ->> 'tmdb_year')::integer
      ));

      select identification.id, identification.first_seen_at, identification.last_seen_at
      into known
      from public.pending_identifications as identification
      where identification.cinema_id = target.cinema_id
        and identification.normalized_source_title = pending.normalized
        and identification.status = 'pending'
      for update;

      if found then
        update public.pending_identifications
        set source_title = pending.movie ->> 'source_title',
          proposed_tmdb_id = (pending.movie ->> 'tmdb_id')::integer,
          search_top_tmdb_id = (pending.movie ->> 'tmdb_search_top_id')::integer,
          proposed_title = pending.movie ->> 'tmdb_title',
          proposed_year = (pending.movie ->> 'tmdb_year')::integer,
          search_top_title = pending.movie ->> 'tmdb_search_top_title',
          search_top_year = (pending.movie ->> 'tmdb_search_top_year')::integer,
          reason = pending_reason,
          last_seen_at = greatest(last_seen_at, record_reading.reference_time)
        where id = known.id;

        if (known.last_seen_at at time zone target.timezone)::date < today then
          identification_alerts := identification_alerts || private.pending_identification_alert(
            target.cinema_slug,
            pending.normalized,
            'open',
            format(
              '%s: o título na fonte "%s" continua em identificação pendente desde %s, com %s. %s Aceite o filme proposto ou escolha outro para liberar as sessões.%s',
              target.cinema_name,
              pending.movie ->> 'source_title',
              to_char(known.first_seen_at at time zone target.timezone, 'DD/MM'),
              private.counted(pending.retained, 'sessão retida', 'sessões retidas'),
              pending_reason,
              pending_links
            ),
            proposed_movie
          );
        end if;
      else
        insert into public.pending_identifications (
          cinema_id, source_title, normalized_source_title, proposed_tmdb_id,
          search_top_tmdb_id, proposed_title, proposed_year, search_top_title, search_top_year,
          reason, first_seen_at, last_seen_at
        )
        values (
          target.cinema_id,
          pending.movie ->> 'source_title',
          pending.normalized,
          (pending.movie ->> 'tmdb_id')::integer,
          (pending.movie ->> 'tmdb_search_top_id')::integer,
          pending.movie ->> 'tmdb_title',
          (pending.movie ->> 'tmdb_year')::integer,
          pending.movie ->> 'tmdb_search_top_title',
          (pending.movie ->> 'tmdb_search_top_year')::integer,
          pending_reason,
          record_reading.reference_time,
          record_reading.reference_time
        );

        identification_alerts := identification_alerts || private.pending_identification_alert(
          target.cinema_slug,
          pending.normalized,
          'open',
          format(
            '%s: o título na fonte "%s" ficou em identificação pendente, com %s. %s Aceite o filme proposto ou escolha outro para liberar as sessões.%s',
            target.cinema_name,
            pending.movie ->> 'source_title',
            private.counted(pending.retained, 'sessão retida', 'sessões retidas'),
            pending_reason,
            pending_links
          ),
          proposed_movie
        );
      end if;
    end loop;
  end if;

  -- A successful reading replaces the cinema's showtimes, and an outdated one
  -- erases them. Any other failure keeps the showtimes whole, and the
  -- sessions of an incomplete reading are discarded instead of mixed in.
  if failure is null or failure = 'outdated' then
    delete from public.sessions where cinema_id = target.cinema_id;
  end if;

  -- The accepted movies enter the catalog with what the source informed about
  -- them, before their sessions.
  if failure is null then
    perform private.record_reading_movies(
      effective,
      target.id,
      target.source_id,
      record_reading.reference_time
    );

    ticket_alerts := private.record_source_tickets(
      effective,
      today,
      target.closed_weekdays,
      target.source_type::public.source_type,
      target.cinema_name,
      record_reading.reference_time
    );

    for entry in
      select listed.session, listed.starts_at, private.reading_movie_id(listed_movie.value) as movie_id
      from private.reading_sessions(effective, today, target.closed_weekdays) as listed
      join jsonb_array_elements(effective -> 'movies') as listed_movie (value)
        on listed_movie.value ->> 'key' = listed.session ->> 'movie_key'
      where listed.outcome = 'accepted'
    loop
      insert into public.sessions (cinema_id, movie_id, reading_id, starts_at, room, audio, format, tags, external_id)
      values (
        target.cinema_id,
        entry.movie_id,
        target.id,
        entry.starts_at,
        entry.session ->> 'room',
        (entry.session ->> 'audio')::public.session_audio,
        (entry.session ->> 'format')::public.session_format,
        array(select jsonb_array_elements_text(entry.session -> 'tags')),
        entry.session ->> 'external_id'
      )
      returning id into new_session_id;

      perform private.record_session_prices(
        new_session_id,
        entry.session -> 'prices',
        target.source_type::public.source_type
      );
    end loop;

    -- The first appearance of a movie without TMDB in the cinema is informed,
    -- and later appearances there are not.
    for appearance in
      select listed_movie.normalized,
        (array_agg(listed_movie.value ->> 'source_title' order by listed.starts_at))[1]
          as source_title,
        count(*)::integer as sessions
      from private.reading_sessions(effective, today, target.closed_weekdays) as listed
      join lateral (
        select listed_entry.value,
          private.normalized_source_title(listed_entry.value ->> 'source_title') as normalized
        from jsonb_array_elements(effective -> 'movies') as listed_entry (value)
        where listed_entry.value ->> 'key' = listed.session ->> 'movie_key'
      ) as listed_movie on true
      where listed.outcome = 'accepted'
        and listed.tmdb_id is null
      group by listed_movie.normalized
      order by listed_movie.normalized
    loop
      insert into public.movie_without_tmdb_appearances (movie_id, cinema_id, first_seen_at)
      select movie.id, target.cinema_id, record_reading.reference_time
      from public.movies as movie
      where movie.normalized_source_title = appearance.normalized
      on conflict (movie_id, cinema_id) do nothing;

      if found then
        without_tmdb_alerts := without_tmdb_alerts || jsonb_build_object(
          'type', 'movie-without-tmdb',
          'subject', 'movie-without-tmdb:' || target.cinema_slug || ':' || appearance.normalized,
          'effect', 'inform',
          'text', format(
            '%s: o título na fonte "%s" não foi encontrado no TMDB e entrou como filme sem TMDB, com %s. Confira se o TMDB tem o filme e a busca deixou de achá-lo.',
            target.cinema_name,
            appearance.source_title,
            private.counted(appearance.sessions, 'sessão aceita', 'sessões aceitas')
          )
        );
      end if;
    end loop;

    -- The sessions of a source title resolved after the cinema's last reading
    -- were retained there and are released here.
    select count(*)::integer
    into released
    from private.reading_sessions(effective, today, target.closed_weekdays) as listed
    join jsonb_array_elements(effective -> 'movies') as listed_movie (value)
      on listed_movie.value ->> 'key' = listed.session ->> 'movie_key'
    join public.resolved_source_titles as resolved
      on resolved.cinema_id = target.cinema_id
      and resolved.normalized_source_title
        = private.normalized_source_title(listed_movie.value ->> 'source_title')
    where listed.outcome = 'accepted'
      and resolved.resolved_at <= target.started_at
      and (last_finished_at is null or resolved.resolved_at > last_finished_at);

    -- A source title identified by the movie video becomes resolved in the
    -- cinema, so the next readings use the chosen movie without opening the
    -- videos, and the alert informs it. A source title already resolved keeps
    -- its resolution, which the reading already followed. Recorded after the
    -- released sessions, which it never releases.
    for identified in
      select distinct on (titles.normalized) titles.normalized, titles.movie
      from (
        select private.normalized_source_title(listed.value ->> 'source_title') as normalized,
          listed.value as movie,
          listed.position
        from jsonb_array_elements(received_reading -> 'movies')
          with ordinality as listed (value, position)
        where listed.value #> '{video_identification,tmdb_search_top_id}' = listed.value -> 'tmdb_id'
      ) as titles
      order by titles.normalized, titles.position
    loop
      insert into public.resolved_source_titles (
        cinema_id, normalized_source_title, source_title, tmdb_id, pending_identification_id,
        resolved_at
      )
      values (
        target.cinema_id,
        identified.normalized,
        btrim(identified.movie ->> 'source_title'),
        (identified.movie ->> 'tmdb_id')::integer,
        null::uuid,
        record_reading.reference_time
      )
      on conflict (cinema_id, normalized_source_title) do nothing;

      if found then
        select movie.title, movie.year::integer
        into chosen_title, chosen_year
        from public.movies as movie
        where movie.tmdb_id = (identified.movie ->> 'tmdb_id')::integer;

        video_alerts := video_alerts || jsonb_build_object(
          'type', 'movie-identified-by-video',
          'subject', 'movie-identified-by-video:' || target.cinema_slug || ':' || identified.normalized,
          'effect', 'inform',
          'text', format(
            '%s: o título na fonte "%s" foi identificado pelo vídeo do filme como %s, com %s. Confira a troca e, se estiver errada, corrija o título na fonte resolvido no banco e recolete o cinema.%s',
            target.cinema_name,
            identified.movie ->> 'source_title',
            private.tmdb_movie_name((identified.movie ->> 'tmdb_id')::integer, chosen_title, chosen_year),
            private.counted(
              (
                select count(*)::integer
                from private.reading_sessions(effective, today, target.closed_weekdays) as listed
                join jsonb_array_elements(effective -> 'movies') as listed_movie (value)
                  on listed_movie.value ->> 'key' = listed.session ->> 'movie_key'
                where listed.outcome = 'accepted'
                  and private.normalized_source_title(listed_movie.value ->> 'source_title')
                    = identified.normalized
              ),
              'sessão aceita',
              'sessões aceitas'
            ),
            E'\nFilme escolhido: ' || private.tmdb_movie_url((identified.movie ->> 'tmdb_id')::integer)
              || E'\nVídeo do filme: ' || (identified.movie #>> '{video_identification,post_url}')
          )
        );
      end if;
    end loop;
  end if;

  -- The first failure of the day opens the occurrence, and the next success
  -- of the cinema resolves it. A failure after another of the same day adds
  -- nothing.
  if failure is not null then
    if last_status is distinct from 'failure'
      or (last_finished_at at time zone target.timezone)::date < today then
      raised_alerts := raised_alerts || private.cinema_alert(
        'collection-failure',
        target.cinema_slug,
        'open',
        format(
          '%s: leitura com falha (%s). Motivo: %s. %s',
          target.cinema_name,
          private.failure_type_name(failure),
          rtrim(btrim(failure_reason), '.'),
          case
            when failure = 'outdated'
              then 'A programação do cinema foi apagada, e o site mostra "atualizando".'
            when keeps_success
              then 'O site continua com a programação da última leitura com sucesso.'
            else 'O cinema continua sem programação, e o site mostra "atualizando".'
          end
        )
      );
    end if;
  elsif last_status = 'failure' then
    raised_alerts := raised_alerts || private.cinema_alert(
      'collection-failure',
      target.cinema_slug,
      'resolve',
      format(
        '%s: a leitura voltou a ter sucesso, com %s.',
        target.cinema_name,
        private.counted(accepted, 'sessão aceita', 'sessões aceitas')
      )
    );
  end if;

  raised_alerts := raised_alerts || identification_alerts || without_tmdb_alerts || video_alerts
    || ticket_alerts;

  -- More than half of the sessions gone is accepted, but alerted.
  if failure is null and previous > 0 and 2 * (accepted + retained) < previous then
    raised_alerts := raised_alerts || private.cinema_alert(
      'session-drop',
      target.cinema_slug,
      'open',
      format(
        '%s: queda brusca de sessões, de %s na última leitura com sucesso%s para %s nesta. As sessões foram aceitas.',
        target.cinema_name,
        previous,
        case when previous_in_window then ', contando só as que ainda estão na janela,' else '' end,
        accepted + retained
      )
    );
  end if;

  if closed_day > 0 then
    raised_alerts := raised_alerts || private.cinema_alert(
      'closed-day-session',
      target.cinema_slug,
      'open',
      format(
        '%s: %s em dia sem funcionamento (%s). Confira se os dias de funcionamento do cinema mudaram.',
        target.cinema_name,
        case when closed_day = 1
          then '1 sessão foi descartada'
          else closed_day || ' sessões foram descartadas'
        end,
        closed_dates
      )
    );
  end if;

  update public.readings
  set status = case when failure is null then 'success' else 'failure' end::public.reading_status,
    failure_type = failure,
    reason = failure_reason,
    collection_release = record_reading.collection_release,
    finished_at = record_reading.reference_time,
    sessions_received = received,
    sessions_discarded = discarded,
    sessions_accepted = accepted,
    sessions_retained = retained,
    sessions_released = released,
    previous_sessions = previous,
    session_dates = kept_dates,
    alerts = raised_alerts,
    no_new_post = reuses_post
  where id = target.id;

  -- The history keeps every post read, even in a failed reading, and the
  -- posts behind the showtimes of a successful one.
  insert into public.read_posts (reading_id, url, published_at, first_day, last_day, showtimes)
  select target.id, post.url, post.published_at, post.first_day, post.last_day, post.showtimes
  from private.posts_in_reading(record_reading.reading) as post
  order by post.published_at, post.url;

  if failure is null and posts is not null then
    insert into public.reading_showtimes_posts (reading_id, read_post_id)
    select target.id, read_post.id
    from jsonb_array_elements(posts) as post (value)
    join public.read_posts as read_post
      on read_post.id = (post.value ->> 'read_post_id')::bigint
      or (
        post.value -> 'read_post_id' = 'null'::jsonb
        and read_post.reading_id = target.id
        and read_post.url = post.value ->> 'url'
      );
  end if;

  return jsonb_build_object(
    'reading_id', target.id,
    'result', case when failure is null then 'success' else 'failure' end,
    'sessions', jsonb_build_object(
      'received', received,
      'discarded', discarded,
      'accepted', accepted,
      'retained', retained
    ),
    'alerts', raised_alerts
  ) || case
    when failure is null then '{}'::jsonb
    else jsonb_build_object('failure_type', failure, 'reason', failure_reason)
  end;
end;
$$;

-- For each active cinema and each day of the window, the one state the site
-- shows, in this precedence: updating, when the last reading that set the
-- cinema's showtimes was outdated or no reading ever set them; closed, on a
-- closed day; with sessions; no sessions, on a day without sessions covered by
-- a post behind the current showtimes; and not announced, on any other open
-- day without sessions, including the days the showtimes kept after a failed
-- reading no longer cover. The build passes the time it is built for.
create or replace function public.site_cinema_days(reference_time timestamptz default now())
returns table (cinema text, date date, state text)
language sql
stable
set search_path = ''
as $$
  select cinema.slug,
    day.date,
    case
      when showtimes_reading.status is distinct from 'success' then 'updating'
      when extract(isodow from day.date)::smallint = any (cinema.closed_weekdays) then 'closed'
      when exists (
        select 1
        from public.sessions as session
        where session.cinema_id = cinema.id and session.date = day.date
      ) then 'with_sessions'
      when private.showtimes_posts_cover(showtimes_reading.id, day.date) then 'no_sessions'
      else 'not_announced'
    end
  from public.cinemas as cinema
  join public.cities as city on city.id = cinema.city_id
  cross join lateral (
    select (reference_time at time zone city.timezone)::date + offset_days as date
    from generate_series(0, 6) as offset_days
  ) as day
  left join lateral private.last_showtimes_reading(cinema.id, reference_time) as showtimes_reading
    on true
  where cinema.active
  order by cinema.slug, day.date;
$$;

grant execute on function private.last_read_post(bigint, timestamptz) to service_role;
grant execute on function private.posts_in_reading(jsonb) to service_role;
grant execute on function private.cinema_posts(bigint, timestamptz, jsonb) to service_role;
grant execute on function private.composing_posts(bigint, timestamptz, jsonb, date) to service_role;
grant execute on function private.post_covers(jsonb, date) to service_role;
grant execute on function private.with_composed_showtimes(jsonb, jsonb) to service_role;
grant execute on function private.showtimes_posts_cover(uuid, date) to service_role;
grant execute on function private.last_showtimes_reading(bigint, timestamptz) to service_role;
