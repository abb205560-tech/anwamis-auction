# مزاد النواميس الإلكتروني

واجهة مزادات عربية ثابتة تستخدم Supabase Auth وPostgres وRealtime. `index.html` للمزاد، و`tiktok-live.html` لإدارة صندوق تعليقات LIVE وطلبات المزايدة. المفتاح الموجود بالواجهة Publishable فقط؛ مفاتيح الخادم لا توضع في HTML أو GitHub.

## TikTok LIVE: ما يعمل وما لا يعمل

لا يوجد حسب وثائق TikTok العامة مسار موثق ومتاح عموماً لاستقبال تعليقات LIVE من بث عشوائي. لا نعتبر أي خدمة طرف ثالث «رسمية» دون إثبات مكتوب من TikTok. خدمات مثل TikTools/SDKs المجتمع ليست endorsed أو معتمدة تلقائياً، وقد تعتمد على بروتوكولات داخلية غير موثقة؛ تحقق من الشروط والمخاطر التجارية مباشرة قبل الاستخدام. لا ترسل كلمة مرور TikTok.

المستودع يجهز واجهة استقبال موقعة، لكن لا يوجد مزود مربوط أو حدث Live حقيقي تم اختباره، لذلك الحالة تظل غير متصلة حتى يصل حدث صالح. صفحة الإدارة لا تدّعي اتصال LIVE بناءً على Realtime وحده؛ يظهر وصول أحداث حديثة عند تسلم webhook.

## التفعيل بعد اختيار مزود يدعم توقيع HMAC

1. نفّذ migrations بالترتيب `202612070001` إلى `202612070004` في Supabase SQL Editor. Migration 004 تضيف RPC ذرية تستخدم جداول inbox المنشأة سابقاً فقط، ولا تنشئ أو تحذف جداول المزادات أو حساباتها.
2. أنشئ secret عشوائياً محلياً (`openssl rand -hex 32`). أدخله في لوحة Supabase **Edge Functions → Secrets** بالاسم `TIKTOK_WEBHOOK_SECRET`. لا تحفظه في repository.
3. من جذر المشروع سجّل CLI واربط المشروع ثم انشر الدالة:

```sh
supabase login
supabase link --project-ref wjpxcttpldxxddaeitqw
supabase functions deploy tiktok-live-webhook --project-ref wjpxcttpldxxddaeitqw --no-verify-jwt
```

4. Webhook endpoint هو `https://wjpxcttpldxxddaeitqw.supabase.co/functions/v1/tiktok-live-webhook`. المزود يجب أن يرسل `POST application/json` وترويسة `x-webhook-signature: sha256=<HMAC-SHA256 hex>` محسوبة على raw body بالسر المشترك. لا تنشر إلى مزود لا يدعم التوقيع/إعادة المحاولة أو لا يوافق على شروطه.
5. افتح https://abb205560-tech.github.io/anwamis-auction/tiktok-live.html، سجّل دخول المدير، عيّن اسم الحساب والرابط والمزاد، واربط اسم TikTok بمشارك بعد التحقق اليدوي من هويته. التعليقات الرقمية تُنشئ طلباً للمراجعة؛ الاعتماد يدوي فقط، ولا يحدث قبل ربط الهوية.

RPC `ingest_tiktok_live_event` تجعل حفظ التعليق وطلب السومة معاملة واحدة. إعادة الإرسال عند HTTP 503 آمنة ومحمية بقيد event ID. HMAC يتحقق من بايتات الجسم الخام قبل parsing، وحجم الجسم محدود إلى 64 KiB. `service_role` مطلوب server-side لوظيفة Edge Function فقط ولا يضاف إلى ملفات المتصفح.

## تحقق التشغيل

لا يمكن التحقق من اتصال TikTok حقيقي أو تنفيذ migration/deploy دون وصول إلى Supabase ومزود LIVE. بعد إعداد الخدمة اختبر حدثاً واحداً موقّعاً من المزود، وكرر نفس event ID للتأكد من عدم تكراره، وتحقق من ظهور سجل التعليق وطلب واحد فقط. ثم اختبر المراجعة اليدوية من حساب المدير. إلى أن تنجح هذه الخطوات، استقبال تعليقات LIVE غير مؤكد وغير معلن أنه يعمل.
