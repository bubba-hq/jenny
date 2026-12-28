// deno-lint-ignore-file no-explicit-any
import { assertEquals } from "@std/assert";
import { callIngestion, readView, withClosedWeekdays } from "./local.ts";
import {
  addDays,
  at,
  cinemaDays,
  dayMonth,
  movie,
  newTmdbId,
  newWeek,
  period,
  post,
  read,
  reading,
  record,
  RELEASE,
  session,
  showtimes,
  start,
  window,
} from "./reading.ts";

// The Cinema do Centro is read in the posts on its Instagram, and it has no
// closed day. In these tests, its post brings the showtimes from Thursday to
// Tuesday.
const CINEMA = "cinema-do-centro";

// A source title new to every run, so its pending identification is new.
const run = crypto.randomUUID().slice(0, 8);

function readPost(
  weeklyPost: ReturnType<typeof post>,
  movies: unknown[],
  sessions: unknown[],
  clock: string,
) {
  return read(CINEMA, "instagram", movies, sessions, clock, { post: weeklyPost });
}

function readWithoutNewPost(clock: string) {
  return read(CINEMA, "instagram", [], [], clock, { no_new_post: true });
}

async function lastReadPosts(clock: string): Promise<Record<string, any>> {
  const { status, body } = await callIngestion("collection-plan", {
    collection_type: "manual",
    cinemas: [CINEMA, "cinemark-riomar"],
  }, { clock });
  assertEquals(status, 200, JSON.stringify(body));
  return Object.fromEntries(body.cinemas.map((cinema: any) => [
    cinema.slug,
    cinema.last_read_post &&
    { ...cinema.last_read_post, published_at: iso(cinema.last_read_post.published_at) },
  ]));
}

function iso(time: string): string {
  return new Date(time).toISOString();
}

function lastPost(weeklyPost: ReturnType<typeof post>) {
  return {
    source: "instagram",
    url: weeklyPost.url,
    published_at: iso(weeklyPost.published_at),
  };
}

// What the history keeps of the reading: the posts it read, with the period,
// and the links of the posts behind its showtimes.
async function history(readingId: string) {
  const [{ status, no_new_post }] = await readView(
    "readings",
    `id=eq.${readingId}&select=status,no_new_post`,
  );
  const read = await readView(
    "read_posts",
    `reading_id=eq.${readingId}&select=url,published_at,first_day,last_day&order=published_at`,
  );
  const composing = await readView(
    "reading_showtimes_posts",
    `reading_id=eq.${readingId}&select=read_posts(url,published_at)`,
  );
  return {
    status,
    no_new_post,
    read_posts: read.map((row) => ({ ...row, published_at: iso(row.published_at) })),
    showtimes_posts: composing.map((row) => row.read_posts)
      .sort((a, b) => iso(a.published_at).localeCompare(iso(b.published_at)))
      .map((row) => row.url),
  };
}

Deno.test("o plano devolve o último post lido de cada cinema, com a fonte, o link e a data", async () => {
  const day = newWeek();
  const thursday = addDays(day, 3);
  const first = post(at(addDays(day, -5), "10:00"));
  const second = post(at(day, "11:30"));

  await readPost(
    first,
    [movie("a", 9400101)],
    [session("a", `${thursday}T18:00`)],
    at(day, "08:00"),
  );
  assertEquals(await lastReadPosts(at(day, "09:00")), {
    [CINEMA]: lastPost(first),
    "cinemark-riomar": null,
  });

  const reused = await readWithoutNewPost(at(day, "10:00"));
  assertEquals(reused.body.result, "success", JSON.stringify(reused.body));
  assertEquals((await lastReadPosts(at(day, "11:00")))[CINEMA], lastPost(first));

  await readPost(
    second,
    [movie("a", 9400101)],
    [session("a", `${thursday}T20:00`)],
    at(day, "12:00"),
  );
  assertEquals((await lastReadPosts(at(day, "13:00")))[CINEMA], lastPost(second));
  assertEquals((await lastReadPosts(at(day, "11:00")))[CINEMA], lastPost(first));
});

Deno.test("uma leitura sem post novo reaproveita a programação do último post lido", async () => {
  const day = newWeek();
  const [, tuesday, , thursday, friday] = window(day);
  const weeklyPost = post(at(addDays(day, -5), "10:00"), period(addDays(day, -4), friday));

  const postReading = await readPost(weeklyPost, [movie("a", 9400111), movie("b", 9400112)], [
    session("a", `${day}T19:00`),
    session("a", `${thursday}T18:00`),
    session("b", `${friday}T20:00`),
  ], at(day, "08:00"));
  assertEquals(postReading.body.sessions.accepted, 3);

  const { status, body } = await readWithoutNewPost(at(tuesday, "08:00"));
  assertEquals(status, 200, JSON.stringify(body));
  assertEquals(body.result, "success");
  assertEquals(body.sessions, { received: 3, discarded: 1, accepted: 2, retained: 0 });
  assertEquals(body.alerts, []);
  assertEquals((await showtimes(CINEMA)).map((row) => [row.movie, row.date]), [
    ["movie-9400111", thursday],
    ["movie-9400112", friday],
  ]);

  assertEquals(await history(postReading.body.reading_id), {
    status: "success",
    no_new_post: false,
    read_posts: [{
      url: weeklyPost.url,
      published_at: iso(weeklyPost.published_at),
      first_day: addDays(day, -4),
      last_day: friday,
    }],
    showtimes_posts: [weeklyPost.url],
  });
  assertEquals(await history(body.reading_id), {
    status: "success",
    no_new_post: true,
    read_posts: [],
    showtimes_posts: [weeklyPost.url],
  });
});

Deno.test("uma leitura sem post novo reaproveita como 2D as sessões do post sem formato", async () => {
  const day = newWeek();
  const [, tuesday, , thursday] = window(day);
  const weeklyPost = post(at(addDays(day, -5), "10:00"));

  await readPost(weeklyPost, [movie("a", 9400201)], [
    session("a", `${thursday}T18:00`, { format: undefined }),
    session("a", `${thursday}T20:00`, { format: "3d" }),
  ], at(day, "08:00"));

  const { body } = await readWithoutNewPost(at(tuesday, "08:00"));
  assertEquals(body.result, "success", JSON.stringify(body));
  assertEquals((await showtimes(CINEMA)).map((row) => [row.starts_at, row.format]), [
    [`${thursday}T18:00:00`, "2d"],
    [`${thursday}T20:00:00`, "3d"],
  ]);
});

// A weekly post from Thursday to Tuesday, read on its Thursday, with the
// sessions on the given days of the period, counted from the Thursday.
async function readWeeklyPost(tmdbId: number, sessionDays: number[]) {
  const thursday = addDays(newWeek(), 3);
  const tuesday = addDays(thursday, 5);
  const weeklyPost = post(at(addDays(thursday, -1), "10:00"), period(thursday, tuesday));
  const { body } = await readPost(
    weeklyPost,
    [movie("a", tmdbId)],
    sessionDays.map((days) => session("a", `${addDays(thursday, days)}T19:00`)),
    at(thursday, "08:00"),
  );
  assertEquals(body.result, "success", JSON.stringify(body));
  return window(thursday);
}

Deno.test("num post de quinta a terça, um dia do período sem sessões é dia sem sessões, e a quarta seguinte é dia sem funcionamento", async () => {
  await withClosedWeekdays("cinema-do-centro", [3], async () => {
    const days = await readWeeklyPost(9400161, [0, 1, 2, 4, 5]);
    const [thursday, friday, saturday, sunday, monday, tuesday, wednesday] = days;

    assertEquals(await cinemaDays(CINEMA, at(thursday, "08:00")), [
      [thursday, "with_sessions"],
      [friday, "with_sessions"],
      [saturday, "with_sessions"],
      [sunday, "no_sessions"],
      [monday, "with_sessions"],
      [tuesday, "with_sessions"],
      [wednesday, "closed"],
    ]);
  });
});

Deno.test("uma leitura sem post novo aplica os dias sem funcionamento do momento à programação reaproveitada", async () => {
  // A post from Monday to Wednesday read while the cinema was closed on
  // Wednesdays, as on 2026-11-03, before the owner reopened that day.
  const monday = newWeek();
  const [, tuesday, wednesday] = window(monday);
  const sessions = [
    session("a", `${tuesday}T19:00`),
    session("a", `${wednesday}T19:00`),
  ];

  await withClosedWeekdays(CINEMA, [3], async () => {
    const { body } = await readPost(
      post(at(monday, "10:00"), period(monday, wednesday)),
      [movie("a", 9400165)],
      sessions,
      at(monday, "12:00"),
    );
    assertEquals(body.sessions, { received: 2, discarded: 1, accepted: 1, retained: 0 });
  });

  const { body } = await readWithoutNewPost(at(tuesday, "08:00"));
  assertEquals(body.result, "success", JSON.stringify(body));
  assertEquals(body.sessions, { received: 2, discarded: 0, accepted: 2, retained: 0 });
  assertEquals(body.alerts, []);
  assertEquals((await showtimes(CINEMA)).map((row) => row.date), [tuesday, wednesday]);
});

Deno.test("uma leitura sem post novo reaproveita o período do último post lido, e os dias depois dele são dias não divulgados", async () => {
  const [, , saturday] = await readWeeklyPost(9400171, [0, 1, 2, 4, 5]);
  const [, sunday, monday, tuesday, wednesday, thursday, friday] = window(saturday);

  const { body } = await readWithoutNewPost(at(saturday, "08:00"));
  assertEquals(body.result, "success", JSON.stringify(body));

  assertEquals(await cinemaDays(CINEMA, at(saturday, "08:00")), [
    [saturday, "with_sessions"],
    [sunday, "no_sessions"],
    [monday, "with_sessions"],
    [tuesday, "with_sessions"],
    [wednesday, "not_announced"],
    [thursday, "not_announced"],
    [friday, "not_announced"],
  ]);
});

Deno.test("uma leitura sem post novo no último dia do período não é desatualizada, mesmo sem sessões de hoje em diante, e no dia seguinte é", async () => {
  const days = await readWeeklyPost(9400181, [0, 1]);
  const [, , , , , tuesday, wednesday] = days;

  const lastDay = await readWithoutNewPost(at(tuesday, "08:00"));
  assertEquals(lastDay.status, 200, JSON.stringify(lastDay.body));
  assertEquals(lastDay.body.result, "success");
  assertEquals(lastDay.body.sessions, { received: 2, discarded: 2, accepted: 0, retained: 0 });
  assertEquals(lastDay.body.alerts, []);
  assertEquals(
    await cinemaDays(CINEMA, at(tuesday, "08:00")),
    window(tuesday).map((date) => [
      date,
      date === tuesday ? "no_sessions" : "not_announced",
    ]),
  );

  const { status, body } = await readWithoutNewPost(at(wednesday, "08:00"));
  assertEquals(status, 200, JSON.stringify(body));
  assertEquals(body.result, "failure");
  assertEquals(body.failure_type, "outdated");
  assertEquals(body.reason, `O período do último post lido terminou em ${dayMonth(tuesday)}.`);
  assertEquals(body.alerts.map((alert: any) => [alert.subject, alert.effect]), [
    [`collection-failure:${CINEMA}`, "open"],
  ]);
  assertEquals(await showtimes(CINEMA), []);
  assertEquals(
    await cinemaDays(CINEMA, at(wednesday, "08:00")),
    window(wednesday).map((date) => [date, "updating"]),
  );
});

Deno.test("as leituras sem post novo não geram session-drop pelas sessões que só passaram, até o último dia do período sem sessões", async () => {
  const days = await readWeeklyPost(9400185, [0, 1, 2, 3, 4]);
  const [, , saturday, sunday, monday, tuesday] = days;

  for (const day of [saturday, sunday, monday, tuesday]) {
    const { status, body } = await readWithoutNewPost(at(day, "08:00"));
    assertEquals(status, 200, JSON.stringify(body));
    assertEquals(body.result, "success");
    assertEquals(body.alerts, [], day);
  }
});

Deno.test("a leitura de um post cujo período já terminou é desatualizada", async () => {
  const day = newWeek();
  const [, tuesday, wednesday] = window(day);

  const { status, body } = await readPost(
    post(at(addDays(day, -5), "10:00"), period(addDays(day, -4), tuesday)),
    [movie("a", 9400191)],
    [session("a", `${tuesday}T19:00`)],
    at(wednesday, "08:00"),
  );
  assertEquals(status, 200, JSON.stringify(body));
  assertEquals(body.result, "failure");
  assertEquals(body.failure_type, "outdated");
  assertEquals(body.reason, `O período do post lido terminou em ${dayMonth(tuesday)}.`);
});

Deno.test("a programação reaproveitada segue as resoluções feitas depois da leitura do post", async () => {
  const day = newWeek();
  const thursday = addDays(day, 3);
  const title = `Filme b ${run}`;

  const postReading = await readPost(post(at(day, "07:00")), [
    movie("a", 9400131),
    movie("b", 9400132, { source_title: title, tmdb_search_top_id: 9400133 }),
  ], [
    session("a", `${thursday}T18:00`),
    session("b", `${thursday}T20:00`),
  ], at(day, "08:00"));
  assertEquals(postReading.body.sessions.retained, 1);

  const resolved = await callIngestion("resolve-pending-identification", {
    cinema: CINEMA,
    source_title: title,
    tmdb_id: 9400132,
  }, { clock: at(day, "09:00") });
  assertEquals(resolved.status, 200, JSON.stringify(resolved.body));

  const { body } = await readWithoutNewPost(at(day, "10:00"));
  assertEquals(body.result, "success");
  assertEquals(body.sessions, { received: 2, discarded: 0, accepted: 2, retained: 0 });
  assertEquals((await showtimes(CINEMA)).map((row) => row.movie), [
    "movie-9400131",
    "movie-9400132",
  ]);
});

// Records a reading without a new post that the ingestion refuses, and then
// closes its reservation with an error, so it does not hold the cinema.
async function refusedWithoutNewPost(clock: string) {
  const started = await start(CINEMA, clock);
  assertEquals(started.status, 201, JSON.stringify(started.body));
  const refused = await record(
    started.body.reading_id,
    reading(CINEMA, "instagram", [], [], { no_new_post: true }),
    clock,
  );
  const closed = await record(
    started.body.reading_id,
    reading(CINEMA, "instagram", [], [], { status: "error", reason: "Leitura recusada." }),
    clock,
  );
  assertEquals(closed.status, 200, JSON.stringify(closed.body));
  return refused;
}

Deno.test("uma leitura sem post novo é recusada quando não há programação de post para reaproveitar", async () => {
  const beforeEveryPost = await refusedWithoutNewPost("2025-01-06T12:00:00-03:00");
  assertEquals(beforeEveryPost.status, 400);
  assertEquals(beforeEveryPost.body.error.code, "invalid_reading");
  assertEquals(beforeEveryPost.body.error.issues, [{
    path: "/reading/no_new_post",
    message: "O cinema não tem post lido para reaproveitar. Leia o post mais recente.",
  }]);

  // A resolution chose a movie outside the catalog after the post was read,
  // and the showtimes of the post do not bring it.
  const day = newWeek();
  const title = `Filme c ${run}`;
  const weeklyPost = post(at(day, "07:00"));
  await readPost(
    weeklyPost,
    [
      movie("c", 9400141, { source_title: title, tmdb_search_top_id: 9400142 }),
    ],
    [session("c", `${addDays(day, 3)}T20:00`)],
    at(day, "08:00"),
  );
  await callIngestion("resolve-pending-identification", {
    cinema: CINEMA,
    source_title: title,
    tmdb_id: newTmdbId(),
  }, { clock: at(day, "09:00") });

  const { status, body } = await refusedWithoutNewPost(at(day, "10:00"));
  assertEquals(status, 400);
  assertEquals(body.error.code, "invalid_reading");
  assertEquals(body.error.issues, [{
    path: "/reading/no_new_post",
    message: `A programação do último post lido, em ${weeklyPost.url}, tem um filme que ainda ` +
      "não está no acervo e que ela não traz completo. Leia o post de novo.",
  }]);
});

// The posts of a reading that brings several, each with its own showtimes.
function withShowtimes(
  readPost: ReturnType<typeof post>,
  movies: unknown[],
  sessions: unknown[],
) {
  return { ...readPost, movies, sessions };
}

function readPosts(posts: unknown[], clock: string) {
  return read(CINEMA, "instagram", [], [], clock, { posts });
}

async function startTimes(): Promise<[string, string][]> {
  return (await showtimes(CINEMA)).map((row) => [row.movie, row.starts_at.slice(0, 16)]);
}

// A weekly post from Saturday to Monday and, on Sunday, the post for that day
// alone, as the Cinema do Centro published on 2026-12-23 and 2026-12-27.
async function readWeekendPost(firstTmdbId: number) {
  const saturday = addDays(newWeek(), 5);
  const [, sunday, monday] = window(saturday);
  const weekendPost = post(at(addDays(saturday, -3), "10:00"), period(saturday, monday));
  const { body } = await readPost(
    weekendPost,
    [movie("a", firstTmdbId), movie("b", firstTmdbId + 1)],
    [saturday, sunday, monday].flatMap((date) => [
      session("a", `${date}T15:00`),
      session("b", `${date}T17:00`),
      session("b", `${date}T19:00`),
    ]),
    at(saturday, "06:00"),
  );
  assertEquals(body.sessions.accepted, 9, JSON.stringify(body));
  return { saturday, sunday, monday, weekendPost };
}

Deno.test("a leitura do card de um dia troca só as sessões daquele dia, e o horário retirado nele some, sem queda brusca", async () => {
  const { saturday, sunday, monday, weekendPost } = await readWeekendPost(9400301);
  const sundayPost = post(at(saturday, "22:00"), period(sunday, sunday));

  // The day post drops the first time, and its key "a" names the other movie.
  const { body } = await readPost(sundayPost, [movie("a", 9400302)], [
    session("a", `${sunday}T17:00`),
    session("a", `${sunday}T19:00`),
  ], at(saturday, "23:00"));

  assertEquals(body.result, "success", JSON.stringify(body));
  assertEquals(body.sessions, { received: 8, discarded: 0, accepted: 8, retained: 0 });
  assertEquals(body.alerts, []);
  assertEquals(await startTimes(), [
    ["movie-9400301", `${saturday}T15:00`],
    ["movie-9400302", `${saturday}T17:00`],
    ["movie-9400302", `${saturday}T19:00`],
    ["movie-9400302", `${sunday}T17:00`],
    ["movie-9400302", `${sunday}T19:00`],
    ["movie-9400301", `${monday}T15:00`],
    ["movie-9400302", `${monday}T17:00`],
    ["movie-9400302", `${monday}T19:00`],
  ]);
  const { read_posts, showtimes_posts } = await history(body.reading_id);
  assertEquals(read_posts.map((row) => row.url), [sundayPost.url]);
  assertEquals(showtimes_posts, [weekendPost.url, sundayPost.url]);
});

Deno.test("no dia seguinte, a leitura do card já vencido e a leitura sem post novo têm sucesso e mantêm os dias que outro post cobre", async () => {
  const { sunday, monday } = await readWeekendPost(9400311);
  const mondaySessions = [
    ["movie-9400311", `${monday}T15:00`],
    ["movie-9400312", `${monday}T17:00`],
    ["movie-9400312", `${monday}T19:00`],
  ];

  const expired = await readPost(
    post(at(sunday, "13:00"), period(sunday, sunday)),
    [movie("a", 9400311)],
    [session("a", `${sunday}T15:00`)],
    at(monday, "06:00"),
  );
  assertEquals(expired.body.result, "success", JSON.stringify(expired.body));
  assertEquals(expired.body.sessions.accepted, 3);
  assertEquals(expired.body.alerts, []);
  assertEquals(await startTimes(), mondaySessions);

  const reused = await readWithoutNewPost(at(monday, "10:00"));
  assertEquals(reused.body.result, "success", JSON.stringify(reused.body));
  assertEquals(reused.body.alerts, []);
  assertEquals(await startTimes(), mondaySessions);

  // The most recently published post is the last read one, though expired.
  assertEquals(
    (await lastReadPosts(at(monday, "11:00")))[CINEMA].published_at,
    iso(at(sunday, "13:00")),
  );

  const outdated = await readWithoutNewPost(at(addDays(monday, 1), "06:00"));
  assertEquals(outdated.body.failure_type, "outdated");
  assertEquals(
    outdated.body.reason,
    `O período do último post lido terminou em ${dayMonth(monday)}.`,
  );
  assertEquals(await startTimes(), []);
  assertEquals(
    await cinemaDays(CINEMA, at(addDays(monday, 1), "06:00")),
    window(addDays(monday, 1)).map((date) => [date, "updating"]),
  );
});

Deno.test("uma leitura com o card semanal e o card do primeiro dia dá o mesmo resultado nas duas ordens", async () => {
  const results = [];
  for (const reversed of [false, true]) {
    const monday = newWeek();
    const [, , , thursday, friday] = window(monday);
    // Both posts name different movies with the same key.
    const posts = [
      withShowtimes(post(at(monday, "10:00"), period(thursday, friday)), [movie("m1", 9400321)], [
        session("m1", `${thursday}T15:00`),
        session("m1", `${friday}T15:00`),
      ]),
      withShowtimes(post(at(thursday, "05:00"), period(thursday, thursday)), [
        movie("m1", 9400322),
      ], [session("m1", `${thursday}T20:00`)]),
    ];
    const { body } = await readPosts(reversed ? posts.reverse() : posts, at(thursday, "06:00"));
    assertEquals(body.result, "success", JSON.stringify(body));
    const { read_posts, showtimes_posts } = await history(body.reading_id);
    assertEquals(read_posts.length, 2);
    assertEquals(showtimes_posts.length, 2);
    results.push({
      sessions: body.sessions,
      days: (await startTimes()).map(([title, start]) => [
        title,
        start.slice(0, 10) === thursday ? "thursday" : "friday",
        start.slice(11),
      ]),
    });
  }

  assertEquals(results[0], {
    sessions: { received: 2, discarded: 0, accepted: 2, retained: 0 },
    days: [
      ["movie-9400322", "thursday", "20:00"],
      ["movie-9400321", "friday", "15:00"],
    ],
  });
  assertEquals(results[1], results[0]);
});

Deno.test("entre dois posts publicados na mesma hora, a ordem na leitura não muda o resultado", async () => {
  const results = [];
  for (const reversed of [false, true]) {
    const monday = newWeek();
    const posts = [9400331, 9400332].map((tmdbId, index) => ({
      ...withShowtimes(post(at(monday, "05:00"), period(monday, monday)), [movie("a", tmdbId)], [
        session("a", `${monday}T20:00`),
      ]),
      url: `https://www.instagram.com/p/mesma-hora-${run}-${monday}-${index}/`,
    }));
    await readPosts(reversed ? posts.reverse() : posts, at(monday, "06:00"));
    const first = await startTimes();
    await readWithoutNewPost(at(monday, "10:00"));
    assertEquals(await startTimes(), first);
    results.push(first.map(([title]) => title));
  }
  assertEquals(results[1], results[0]);
  assertEquals(results[0].length, 1);
});

Deno.test("um card semanal publicado depois de um card do dia troca os dias que cobre", async () => {
  const thursday = addDays(newWeek(), 3);
  const [, friday] = window(thursday);
  await readPost(
    post(at(addDays(thursday, -2), "10:00"), period(thursday, thursday)),
    [movie("a", 9400341)],
    [session("a", `${thursday}T15:00`)],
    at(addDays(thursday, -1), "06:00"),
  );
  await readPost(
    post(at(addDays(thursday, -1), "10:00"), period(thursday, friday)),
    [movie("a", 9400342)],
    [session("a", `${thursday}T18:00`), session("a", `${friday}T18:00`)],
    at(thursday, "06:00"),
  );
  assertEquals(await startTimes(), [
    ["movie-9400342", `${thursday}T18:00`],
    ["movie-9400342", `${friday}T18:00`],
  ]);

  // Read late, a post published before the weekly one replaces none of its days.
  await readPost(
    post(at(addDays(thursday, -3), "10:00"), period(friday, friday)),
    [movie("a", 9400341)],
    [session("a", `${friday}T15:00`)],
    at(thursday, "10:00"),
  );
  assertEquals(await startTimes(), [
    ["movie-9400342", `${thursday}T18:00`],
    ["movie-9400342", `${friday}T18:00`],
  ]);
});

Deno.test("um post lido de novo vale pela última leitura dele", async () => {
  const day = newWeek();
  const samePost = post(at(day, "05:00"), period(day, day));
  await readPost(samePost, [movie("a", 9400351)], [
    session("a", `${day}T15:00`),
    session("a", `${day}T18:00`),
  ], at(day, "06:00"));
  const { body } = await readPost(samePost, [movie("a", 9400351)], [
    session("a", `${day}T18:30`),
  ], at(day, "10:00"));
  assertEquals(body.sessions.received, 1);
  assertEquals(await startTimes(), [["movie-9400351", `${day}T18:30`]]);
});

Deno.test("os estados dos dias seguem os períodos da composição, com dia sem sessões e dia não divulgado", async () => {
  const [monday, tuesday, wednesday, thursday, friday, saturday, sunday] = window(newWeek());
  await readPosts([
    withShowtimes(post(at(addDays(monday, -1), "10:00"), period(monday, wednesday)), [
      movie("a", 9400361),
    ], [session("a", `${monday}T19:00`), session("a", `${tuesday}T19:00`)]),
    // The post for Tuesday takes its only session off.
    withShowtimes(post(at(addDays(monday, -1), "12:00"), period(tuesday, tuesday)), [], []),
    withShowtimes(post(at(addDays(monday, -1), "14:00"), period(friday, friday)), [
      movie("a", 9400361),
    ], [session("a", `${friday}T19:00`)]),
  ], at(monday, "06:00"));

  assertEquals(await cinemaDays(CINEMA, at(monday, "08:00")), [
    [monday, "with_sessions"],
    [tuesday, "no_sessions"],
    [wednesday, "no_sessions"],
    [thursday, "not_announced"],
    [friday, "with_sessions"],
    [saturday, "not_announced"],
    [sunday, "not_announced"],
  ]);
});

Deno.test("a identificação pendente conta as sessões retidas de todos os posts da composição, e a leitura só é retida quando nenhuma sessão é aceita", async () => {
  const day = newWeek();
  const [, tuesday, wednesday] = window(day);
  const title = `Filme retido ${run}`;
  const pending = movie("m1", newTmdbId(), { source_title: title, tmdb_search_top_id: null });
  const { body } = await readPosts([
    withShowtimes(post(at(day, "04:00"), period(day, wednesday)), [pending], [
      session("m1", `${day}T15:00`),
      session("m1", `${tuesday}T15:00`),
      session("m1", `${wednesday}T15:00`),
    ]),
    withShowtimes(post(at(day, "05:00"), period(day, day)), [pending], [
      session("m1", `${day}T15:00`),
      session("m1", `${day}T17:00`),
    ]),
  ], at(day, "06:00"));

  assertEquals(body.failure_type, "retained", JSON.stringify(body));
  assertEquals(body.sessions, { received: 4, discarded: 0, accepted: 0, retained: 4 });
  const alerts = body.alerts.filter((alert: any) => alert.type === "pending-identification");
  assertEquals(alerts.length, 1);
  assertEquals(alerts[0].text.includes("com 4 sessões retidas"), true, alerts[0].text);

  const partial = await readPost(
    post(at(day, "09:00"), period(day, day)),
    [movie("a", 9400371)],
    [session("a", `${day}T20:00`)],
    at(day, "10:00"),
  );
  assertEquals(partial.body.result, "success", JSON.stringify(partial.body));
  assertEquals(partial.body.sessions, { received: 3, discarded: 0, accepted: 1, retained: 2 });
});

Deno.test("uma leitura com vários posts já vencidos e nenhum outro válido é desatualizada", async () => {
  const day = newWeek();
  const [, tuesday, wednesday] = window(day);
  const { body } = await readPosts([
    withShowtimes(post(at(day, "05:00"), period(day, day)), [], []),
    withShowtimes(post(at(day, "06:00"), period(day, tuesday)), [], []),
  ], at(wednesday, "06:00"));
  assertEquals(body.failure_type, "outdated", JSON.stringify(body));
  assertEquals(body.reason, `O período dos posts lidos terminou em ${dayMonth(tuesday)}.`);
  assertEquals((await history(body.reading_id)).showtimes_posts, []);
});

Deno.test("uma leitura com posts é recusada com o caminho do filme no post, ou com o link do post já lido que precisa ser lido de novo", async () => {
  const day = newWeek();
  const [, tuesday, wednesday] = window(day);
  const refusal = async (clock: string, posts: unknown[]) => {
    const started = await start(CINEMA, clock);
    const refused = await record(
      started.body.reading_id,
      reading(CINEMA, "instagram", [], [], { posts }),
      clock,
    );
    await record(
      started.body.reading_id,
      reading(CINEMA, "instagram", [], [], { status: "error", reason: "Leitura recusada." }),
      clock,
    );
    assertEquals(refused.status, 400, JSON.stringify(refused.body));
    return refused.body.error.issues;
  };

  const good = withShowtimes(post(at(day, "05:00"), period(day, day)), [movie("a", 9400381)], [
    session("a", `${day}T19:00`),
  ]);
  const withoutTitles = withShowtimes(post(at(day, "04:00"), period(tuesday, tuesday)), [
    movie("a", 9400381),
    movie("b", newTmdbId(), { tmdb: undefined }),
  ], [session("b", `${tuesday}T19:00`)]);
  assertEquals(await refusal(at(day, "06:00"), [good, withoutTitles]), [{
    path: "/reading/posts/1/movies/1/tmdb",
    message: "Um filme novo precisa do title e do original_title do TMDB.",
  }]);

  // The owner resolves a source title to a movie the post read did not bring.
  const title = `Filme incompleto ${run}`;
  const weeklyPost = post(at(day, "05:00"), period(day, wednesday));
  await readPost(weeklyPost, [
    movie("a", newTmdbId(), { source_title: title, tmdb_search_top_id: null }),
    movie("b", 9400381),
  ], [
    session("a", `${wednesday}T19:00`),
    session("b", `${day}T19:00`),
  ], at(day, "08:00"));
  await callIngestion("resolve-pending-identification", {
    cinema: CINEMA,
    source_title: title,
    tmdb_id: newTmdbId(),
  }, { clock: at(day, "09:00") });

  const dayPost = withShowtimes(post(at(day, "09:00"), period(day, day)), [
    movie("a", 9400381),
  ], [session("a", `${day}T21:00`)]);
  assertEquals(await refusal(at(day, "10:00"), [dayPost]), [{
    path: "/reading/posts",
    message: `A programação do post já lido, em ${weeklyPost.url}, tem um filme que ainda não ` +
      "está no acervo e que ela não traz completo. Leia o post de novo.",
  }]);
});

Deno.test("uma leitura de post sem a fonte, o link, a data ou o período, ou sem post novo com filmes ou sessões, é erro de contrato", async () => {
  const valid = () => ({
    reading_id: crypto.randomUUID(),
    collection_release: RELEASE,
    reading: reading(CINEMA, "instagram", [movie("a", 9400151)], [
      session("a", "2026-10-08T19:00"),
    ], { post: post("2026-10-01T10:00:00-03:00", period("2026-10-01", "2026-10-08")) }),
  });
  const cases: [string, (body: any) => void, string[]][] = [
    ["sem a fonte", (b) => delete b.reading.source, ["/reading/source"]],
    ["sem o post", (b) => delete b.reading.post, ["/reading/post"]],
    ["post sem o link", (b) => delete b.reading.post.url, ["/reading/post/url"]],
    ["post sem a data", (b) => delete b.reading.post.published_at, ["/reading/post/published_at"]],
    ["data do post sem fuso", (b) => b.reading.post.published_at = "2026-10-01T10:00", [
      "/reading/post/published_at",
    ]],
    ["post sem o período", (b) => delete b.reading.post.period, ["/reading/post/period"]],
    ["período sem o último dia", (b) => delete b.reading.post.period.last_day, [
      "/reading/post/period/last_day",
    ]],
    ["período com um dia inexistente", (b) => b.reading.post.period.first_day = "2026-02-30", [
      "/reading/post/period/first_day",
    ]],
    [
      "último dia antes do primeiro",
      (b) => b.reading.post.period = period("2026-10-06", "2026-10-01"),
      [
        "/reading/post/period/last_day",
      ],
    ],
    ["post e sem post novo", (b) => {
      b.reading.no_new_post = true;
      b.reading.movies = [];
      b.reading.sessions = [];
    }, ["/reading/no_new_post"]],
    ["sessão fora do período do post", (b) => {
      b.reading.sessions.push(session("a", "2026-10-09T19:00"));
    }, ["/reading/sessions/1/starts_at"]],
    ["post e posts", (b) => {
      b.reading.posts = [{ ...post(), movies: [], sessions: [] }];
      b.reading.movies = [];
      b.reading.sessions = [];
    }, ["/reading/posts"]],
    ["posts vazio", (b) => {
      delete b.reading.post;
      b.reading.posts = [];
      b.reading.movies = [];
      b.reading.sessions = [];
    }, ["/reading/posts"]],
    ["posts com filmes e sessões fora dos posts", (b) => {
      delete b.reading.post;
      b.reading.posts = [{ ...post(), movies: [], sessions: [] }];
    }, ["/reading/movies", "/reading/sessions"]],
    ["o mesmo link em dois posts", (b) => {
      const { post: single, movies, sessions } = b.reading;
      delete b.reading.post;
      b.reading.posts = [{ ...single, movies, sessions }, { ...single, movies, sessions }];
      b.reading.movies = [];
      b.reading.sessions = [];
    }, ["/reading/posts/1/url"]],
    ["posts com chave repetida, sessão sem filme e sessão fora do período", (b) => {
      const { post: single, movies, sessions } = b.reading;
      delete b.reading.post;
      b.reading.posts = [{ ...single, movies, sessions }, {
        ...post(),
        movies: [movie("a", 9400151), movie("a", 9400152)],
        sessions: [session("b", "2026-10-08T19:00"), session("a", "2026-10-20T19:00")],
      }];
      b.reading.movies = [];
      b.reading.sessions = [];
    }, [
      "/reading/posts/1/movies/1/key",
      "/reading/posts/1/sessions/0/movie_key",
      "/reading/posts/1/sessions/1/starts_at",
    ]],
    ["posts numa leitura de outra fonte", (b) => {
      b.reading = reading("cine-alquimia", "ingresso_com", [], [], {
        posts: [{ ...post(), movies: [], sessions: [] }],
      });
    }, ["/reading/posts"]],
    ["sem post novo com filmes e sessões", (b) => {
      delete b.reading.post;
      b.reading.no_new_post = true;
    }, ["/reading/movies", "/reading/sessions"]],
    ["sem post novo com filmes", (b) => {
      delete b.reading.post;
      b.reading.no_new_post = true;
      b.reading.sessions = [];
    }, ["/reading/movies"]],
    ["post numa leitura com erro", (b) => {
      b.reading.status = "error";
      b.reading.reason = "O site não respondeu.";
    }, ["/reading/post"]],
    ["post numa leitura de outra fonte", (b) => {
      b.reading.cinema = "cine-alquimia";
      b.reading.source = "ingresso_com";
    }, ["/reading/post"]],
    ["sem post novo numa leitura de outra fonte", (b) => {
      b.reading = reading("cine-alquimia", "ingresso_com", [], [], { no_new_post: true });
    }, ["/reading/no_new_post"]],
  ];

  for (const [name, change, paths] of cases) {
    const body = valid();
    change(body);
    const response = await callIngestion("record-reading", body);
    assertEquals(response.status, 400, name);
    assertEquals(response.body.error.code, "invalid_request", name);
    assertEquals(response.body.error.issues.map((issue: any) => issue.path), paths, name);
  }
});
