-- Run only against the local webring database after applying its migrations.
-- Synthetic fixtures and their changes are rolled back, including on assertion failure.
\set ON_ERROR_STOP on
begin;
set local plpgsql.check_asserts = on;

do $$
declare
    member uuid := gen_random_uuid();
    member_ring integer;
    down_count integer;
    credited boolean;
    changed integer;
begin
    insert into auth.users (id, email, raw_user_meta_data)
    values (member, 'health-test-' || member || '@mail.utoronto.ca',
            '{"name":"Health test","domain":"https://health-test.example"}'::jsonb);
    select p.ring_id into strict member_ring from public.profile p where p.id = member;

    select consecutive_down into down_count from public.record_ring_check(member, 'unreachable', 503, 10);
    assert down_count = 1, 'A 503 must start the down streak';
    select consecutive_down into down_count from public.record_ring_check(member, 'unreachable', null, 10);
    assert down_count = 2, 'No response must advance the down streak';
    select consecutive_down into down_count from public.record_ring_check(member, 'unreachable', 403, 10);
    assert down_count = 0, 'Bot protection must not count as downtime';
    select consecutive_down into down_count from public.record_ring_check(member, 'unreachable', 404, 10);
    assert down_count = 1, 'A 404 must count as downtime';
    select consecutive_down into down_count from public.record_ring_check(member, 'unreachable', 410, 10);
    assert down_count = 2, 'A 410 must count as downtime';
    select consecutive_down into down_count from public.record_ring_check(member, 'found', 200, 42);
    assert down_count = 0, 'A working site must recover';
    assert (select count(*) = 6 from public.ring_check_log where profile_id = member), 'Every check must be logged';
    assert (select last_http_status = 200 and last_latency_ms = 42
            from public.ring_link_state where profile_id = member), 'Response details must be saved';

    update public.ring_link_state set consecutive_down = 1, last_checked_at = now() - interval '21 hours'
    where profile_id = member;
    assert exists (select 1 from public.ring_checks_due(100000) where id = member), 'Recently down sites need a daily recheck';
    update public.ring_link_state set consecutive_down = 7 where profile_id = member;
    assert not exists (select 1 from public.ring_checks_due(100000) where id = member), 'Long-dead sites must wait their weekly turn';
    update public.ring_link_state set last_checked_at = now() - interval '7 days' where profile_id = member;
    assert exists (select 1 from public.ring_checks_due(100000) where id = member), 'Long-dead sites still need weekly rechecks';

    select public.record_widget_click(member_ring, 'synthetic-first') into credited;
    assert not credited, 'One visitor cannot verify a widget';
    select public.record_widget_click(member_ring, 'synthetic-first') into credited;
    assert not credited, 'Repeated clicks by one visitor cannot verify a widget';
    select public.record_widget_click(member_ring, 'synthetic-second') into credited;
    assert credited, 'Two distinct visitors must verify a widget';
    assert (select consecutive_down = 0 from public.ring_link_state where profile_id = member), 'Verified clicks must clear downtime';

    update public.ring_link_state set consecutive_down = 3 where profile_id = member;
    perform set_config('request.jwt.claim.sub', member::text, true);
    set local role authenticated;
    update public.profile set domain = 'https://health-test-changed.example' where id = member;
    get diagnostics changed = row_count;
    reset role;
    assert changed = 1, 'A member must be able to update their own domain';
    assert (select consecutive_down = 0 from public.ring_link_state where profile_id = member), 'Domain changes must reset downtime despite RLS';
    assert (select not is_verified and validated_user_component = 'disconnected'
            from public.profile where id = member), 'Domain changes must reset verification';

    insert into public.ring_check_log (profile_id, result, checked_at)
    values (member, 'found', now() - interval '91 days');
    perform public.record_ring_check(member, 'found', 200, 42);
    assert not exists (select 1 from public.ring_check_log where profile_id = member and checked_at < now() - interval '90 days'), 'Old logs must be pruned';
    assert not has_function_privilege('authenticated', 'public.record_ring_check(uuid,text,integer,integer)', 'EXECUTE'), 'Members cannot write checker results';
    assert not has_function_privilege('anon', 'public.ring_checks_due(integer)', 'EXECUTE'), 'Anonymous users cannot read the check queue';
    raise notice 'Link health database assertions passed';
end;
$$;

rollback;
