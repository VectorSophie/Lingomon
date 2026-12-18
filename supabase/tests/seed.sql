-- TEST ONLY. Synthetic data shaped like production (4 auth users, 2 profiles). No real user data.
insert into auth.users (id, email, raw_app_meta_data) values
  ('00000000-0000-0000-0000-00000000000a', 'a@example.test', '{"provider": "google"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@example.test', '{"provider": "google"}'),
  ('00000000-0000-0000-0000-00000000000c', 'c@example.test', '{"provider": "email"}'),
  ('00000000-0000-0000-0000-00000000000d', 'd@example.test', '{"provider": "google"}');

insert into public.profiles (id, username, avatar_id, rating, wins, losses, total_words, updated_at, title, avatar_seed,
                             featured_badge, data) values
  ('00000000-0000-0000-0000-00000000000a', 'Ay', 1, 1100, 6, 2, 3, '2026-01-02 03:04:05+00', 'Word Master', 'seed-a',
   'first_catch',
   '{"wordDex": {"serendipity": {"count": 2, "rarity": "rare", "firstCaught": 1735689600000,
                                 "domains": ["en.wikipedia.org", "mail.example.com"],
                                 "snippets": ["a fortunate serendipity in the inbox of a private thread"]},
                 "vector": {"count": 1, "rarity": "common", "domains": ["news.example.org"],
                            "snippets": ["vector search for the private medical record"]},
                 "matrix": {"count": 1, "rarity": "epic", "domains": ["bank.example"], "snippets": ["the matrix of your account"]}},
     "achievements": {"first": true}, "streakData": {"current": 4, "last": "2026-01-01"},
     "sitesExplored": ["en.wikipedia.org", "mail.example.com", "news.example.org", "bank.example"],
     "badges": ["first_catch"]}'),
  ('00000000-0000-0000-0000-00000000000b', 'Bee', 1, 1200, 10, 4, 1, '2026-01-03 00:00:00+00', 'Rookie Trainer', null,
   null, '{"wordDex": {"chaos": {"count": 1, "rarity": "epic", "domains": ["forum.example"], "snippets": ["chaos"]}}}');

insert into public.battle_teams (user_id, team_data, team_power) values
  ('00000000-0000-0000-0000-00000000000a', '[{"word": "serendipity", "rarity": "rare"}, {"word": "matrix", "rarity": "epic"}]', 420),
  ('00000000-0000-0000-0000-00000000000b', '[{"word": "chaos", "rarity": "epic"}]', 380);

insert into public.friendships (user_id, friend_id, status) values
  ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000b', 'accepted');

insert into public.battle_history (user_id, opponent_id, opponent_name, opponent_avatar, result, rating_change, player_team,
                                   opponent_team) values
  ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000b', 'Bee', '00000000-0000-0000-0000-00000000000b',
   'win', 8, '[{"word": "matrix", "rarity": "epic"}]', '[{"word": "chaos", "rarity": "epic"}]'),
  ('00000000-0000-0000-0000-00000000000a', null, 'Wild Bot', 'bot_0.42', 'loss', -3, '[{"word": "vector", "rarity": "common"}]',
   '[{"word": "run", "rarity": "common"}]'),
  ('00000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-00000000000a', 'Ay', 'seed-a', 'loss', -6, '[]', '[]');
