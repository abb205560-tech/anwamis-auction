# مزاد النواميس الإلكتروني

واجهة مزادات عربية ثابتة تستخدم Supabase Auth وPostgres وRealtime. `index.html` للمزاد، و`tiktok-live.html` لإدارة صندوق تعليقات LIVE وطلبات المزايدة. المفتاح الموجود بالواجهة Publishable فقط؛ مفاتيح الخادم لا توضع في HTML أو JavaScript أو GitHub.

## TikTok LIVE: الوضع الفعلي

وثائق TikTok العامة لا تعرض واجهة موثقة ومتاحة عموماً لاستقبال تعليقات LIVE لحظياً من بث الحسابات. لذلك لا ندّعي أن تعليقاً وصل قبل اختبار حدث حقيقي، ولا نستخدم خدمة غير رسمية بلا موافقة المستخدم. خدمات مثل TikTools أو مكتبات المجتمع ليست رسمياً معتمدة تلقائياً من TikTok؛ تحقق من شروطها وتفويضها والتكلفة الحالية مباشرة قبل استخدامها. لا ترسل كلمة مرور TikTok.

## تفعيل صندوق استقبال التعليقات (بعد اختيار مزود HMAC)

1. إذا كانت migrations `001`–`004` مطبقة، **لا تعِد تشغيلها**. شغّل فقط migration `202612070005_canonical_tiktok_bid_parse.sql` مرة واحدة من Supabase SQL Editor؛ هي تستبدل منطق RPC الحالي وتستخدم الجداول الموجودة دون تعديل بيانات المزادات أو المستخدمين. إذا لم تطبق بعد، نفذ migrations بالتسلسل `001` ثم `002` ثم `003` ثم `004` ثم `005`.
2. أنشئ secret عشوائياً محلياً (`openssl rand -hex 32`) وأضفه من Supabase **Edge Functions → Secrets** بالاسم `TIKTOK_WEBHOOK_SECRET`. لا تحفظه في GitHub أو HTML.
3. من جذر المشروع:

```sh
supabase login
supabase link --project-ref wjpxcttpldxxddaeitqw
supabase functions deploy tiktok-live-webhook --project-ref wjpxcttpldxxddaeitqw --no-verify-jwt
```

4. نقطة Webhook: `https://wjpxcttpldxxddaeitqw.supabase.co/functions/v1/tiktok-live-webhook`. على المزود أن يرسل POST `application/json` مع `x-webhook-signature: sha256=<HMAC-SHA256 hex>` المحسوب على body الخام بنفس السر. لا تضبط هذه الدالة لدى مزود لا يدعم التوقيع وإعادة المحاولة.
5. افتح https://abb205560-tech.github.io/anwamis-auction/tiktok-live.html وسجّل دخول المدير. اضبط اسم الحساب والرابط والمزاد. تحقق يدوياً من هوية كل مشارك واربطه بحساب Supabase.

Webhook يتحقق من HMAC على بايتات body الخام، يرفض JSON غير الكائني والطلبات الأكبر من 64KiB، ويخزن التعليق وطلب السومة ذرياً عبر `ingest_tiktok_live_event`. الأرقام ASCII والعربية والفارسية (مثل `5000` و`5000 ريال` و`٥٠٠٠`) تنشئ طلب مراجعة فقط؛ التعليقات العادية لا تنشئ طلباً. إعادة إرسال `provider_event_id` نفسه لا يكرر التعليق أو الطلب. الاعتماد اليدوي في لوحة الإدارة يفحص الهوية والحساب الموقوف والسعر الحالي. تعليقات/مزايدات Webhook لا تُعتمد تلقائياً.

`service_role` يستخدم في Edge Function server-side فقط. Supabase عادة يحقن `SUPABASE_URL` و`SUPABASE_SERVICE_ROLE_KEY` في بيئة الوظيفة؛ لا تضفهما إلى واجهة الموقع ولا repository. تأكد من إعداد الدالة `verify_jwt = false` فقط لأن التحقق المستقل من توقيع HMAC مفعل داخل الدالة.

## اختبار وتشغيل

لا أملك وصولاً إلى لوحة Supabase أو اعتماد المزود، لذلك لم أطبق migration على قاعدة حيّة، ولم أنشر Edge Function، ولم أختبر بث TikTok حقيقياً. لا تعلن استقبال LIVE بأنه يعمل حتى يرسل المزود حدثاً موقّعاً حقيقياً، يظهر مرة واحدة في لوحة الإدارة، وتؤدي إعادة الحدث إلى duplicate دون تكرار الطلب. بعدها اختبر قبول/رفض المزايدة وتحديث السعر عبر Realtime من جهاز/جلسة ثانية.
