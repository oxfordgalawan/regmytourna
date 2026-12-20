UPDATE auth.users
SET banned_until = '2099-01-01'::timestamptz
WHERE lower(email) = 'j.mercado.ph@gmail.com';

DELETE FROM auth.sessions
WHERE user_id IN (
  SELECT id FROM auth.users WHERE lower(email) = 'j.mercado.ph@gmail.com'
);