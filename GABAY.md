# Paglipat sa Supabase (Diesel Utilization System)

Sa GitHub Pages pa rin naka-host ang site. Ang Supabase ang magiging database at sign-in, kapalit ng Firebase.

## Mga file

| File | Para saan |
|---|---|
| `index.html` (Firebase) | Ang kasalukuyang system, may bagong **Download backup** na button. I-upload muna ito para makuha ang lahat ng records. |
| `supabase/index.html` | Ang system para sa Supabase. Ito ang papalit sa `index.html` sa GitHub. |
| `supabase/schema.sql` | Ang database: mga table, ang mga patakaran ng bawat role, at live updates. |

> **Huwag kailanman** ilagay sa `index.html` o ibigay kaninuman ang **service_role / secret key**. Ang kailangan lang ay ang **Project URL** at ang **anon / publishable key**. Pareho silang ligtas maging public, dahil ang database mismo ang nagbabantay sa access.

## A. Kunin ang lahat ng records sa Firebase

1. I-upload sa GitHub ang bagong `index.html` (ang Firebase version).
2. Mag-sign in bilang head (`aroxas`).
3. Pumunta sa **Units & Setup**, hanapin ang **Backup and moving data**, at pindutin ang **Download backup**.
4. Itago ang file na `diesel-backup-YYYY-MM-DD.json`.

## B. Ihanda ang Supabase

1. Gumawa ng project sa supabase.com. Mas mabuti ang region na **Southeast Asia (Singapore)**.
2. Buksan ang **SQL Editor** at gumawa ng **New query**. I-paste ang buong `schema.sql` at pindutin ang **Run**. Dapat lumabas ang "Success". Ligtas itong patakbuhin ulit.
3. Pumunta sa **Authentication → Sign In / Providers → Email**:
   - **Confirm email: OFF.** Walang email na ipinapadala sa mga username, kaya kailangang naka-off ito.
   - Dapat naka-**ON** ang **Allow new users to sign up**. Dito dumadaan ang pagdagdag ng account mula sa app; walang makakabasa ng records kung walang profile na ginawa ang head.
4. Gawin ang sign-in ng head sa **Authentication → Users → Add user → Create new user**:
   - Email: `aroxas@bigben-diesel.local`
   - Password: isang pansamantalang password
   - I-tick ang **Auto Confirm User**.
5. Bumalik sa **SQL Editor** at patakbuhin:
   ```sql
   select public.dus_bootstrap_head('aroxas', 'Aries Roxas');
   ```
   Dapat lumabas ang `Head account ready: aroxas@bigben-diesel.local`.
6. Sa **Project Settings → API** (o sa **Connect** button), kopyahin ang:
   - **Project URL** (hal. `https://abcd1234.supabase.co`)
   - **anon** o **publishable** key

## C. Ilagay ang URL at key sa `supabase/index.html`

Ipadala sa akin ang Project URL at anon key, at ako ang maglalagay. O gawin mo mismo:

1. Buksan ang `supabase/index.html` sa Notepad.
2. Hanapin (Ctrl+F) ang `YOUR-PROJECT`. Palitan ang `https://YOUR-PROJECT.supabase.co` ng Project URL mo.
3. Hanapin ang `YOUR-ANON-KEY` at palitan ito ng anon / publishable key.
4. I-save.

## D. Ilipat ang records

1. I-upload sa GitHub ang `supabase/index.html` bilang `index.html`, kapalit ng Firebase version.
2. Buksan ang site at mag-sign in bilang `aroxas` gamit ang pansamantalang password. Hihingi ito ng bagong password.
3. Pumunta sa **Units & Setup → Backup and moving data**:
   - Piliin ang backup file.
   - I-tick ang **I understand that the records in this database are replaced**.
   - Pindutin ang **Load backup**.
4. Kapag tapos na, may madodownload na `temporary-passwords-….csv`:
   - May bagong pansamantalang password ang bawat account (maliban sa iyo).
   - Ibigay sa bawat tao ang kanila. Papalitan nila ito sa unang sign-in.
   - Burahin ang file pagkatapos.
5. Tingnan na kumpleto ang records:
   - Dashboard
   - Logs
   - Vehicle list
   - Accounts

Kung huminto ang load dahil sa error:
- Itago ang password file kung may na-download na.
- Ayusin ang problema at i-load ulit ang parehong file **sa parehong browser**. Gagamitin nito ang parehong mga sign-in at password, at papalitan nito ang na-load na.

Para sa seguridad, **isang beses lang puwedeng mag-load**. Pagkatapos ng matagumpay na load, sarado na ito. Kung kailangan mong mag-load ulit (hal. mula sa backup), patakbuhin muna ito sa SQL Editor:
```sql
select public.dus_allow_import();
```

Gawin ang load bago ipagamit ang system sa iba, para walang nagse-save habang naglo-load.

Hindi malilipat ang mga lumang password, dahil hindi ito mababasa ng kahit sino mula sa Firebase. Kaya bagong pansamantalang password ang ibinibigay sa bawat account.

## Pagkatapos lumipat

- **Backup:** walang automatic backup ang Free plan. Mag-**Download backup** linggo-linggo at itago ito sa ligtas na lugar.
- **Pause:**
  - Napo-pause ang Free project kapag 7 araw na walang gumagamit. Hindi ito mangyayari kung araw-araw ginagamit ang system.
  - Kung ma-pause, buksan ang project sa supabase.com at pindutin ang **Restore**.
- **Pro plan ($25/buwan):** may daily backups na, at walang pause.
- **Firebase:** puwedeng iwan muna bilang reserba. Hindi na ito magagalaw ng bagong system.

## Kaibahan sa Firebase

| | Firebase | Supabase |
|---|---|---|
| Walang internet habang nagse-save | Naitatabi muna sa device at ina-upload pagbalik ng internet | Hindi nase-save. Lalabas ang "No connection"; i-save ulit pagbalik ng internet. |
| Mga patakaran (roles, closed months, approvals, edit history) | `firestore.rules` | `schema.sql`, parehong patakaran |
| Live updates | Oo | Oo |
