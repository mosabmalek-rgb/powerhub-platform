-- Disposable clean-baseline seed candidate. Source blobs:
-- 20261002171000_powerhub_ai_support_knowledge_seed.sql 30e87fb901879e6f4ea49127a6aeb666205e6247
-- 20261005113000_powerhub_ai_operational_knowledge.sql 413803223b7ead45b6551d6fb91452290dbe6db0
-- 20261006100000_powerhub_ai_operational_knowledge_expansion.sql 9b888c8e084c0ecdae4caf99675c0edad961f4e8
-- Run inside the existing disposable acceptance transaction; no identity creation,
-- no hosted application, no privilege changes, no overwrite of existing articles.
DO $guard$ BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable knowledge seed only';
 END IF;
END $guard$;
CREATE TEMP TABLE cba_knowledge_seed_payload ON COMMIT DROP AS
with seed(
  title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,
  search_aliases,audience,source,version,published_at
) as (
values
(
  'ما هي منصة PowerHub؟','ما وظيفة PowerHub؟',
  '["ما الذي أستطيع عمله في المنصة؟","كيف أستخدم PowerHub؟"]',
  'PowerHub منصة لإدارة عمليات صاحب المولد وبيع الكهرباء، وتشمل إدارة المشتركين والعدادات والقراءات والفواتير والتحصيل وبعض العمليات الميدانية والرسائل النصية والاشتراك في خدمات المنصة.',
  'general',null,null,'published','power hub,بورهب,المنصة','generator_owner','powerhub',1,now()
),
(
  'كيف أعرف حالة اشتراكي؟','كيف أعرف متى ينتهي اشتراكي؟',
  '["متى ينتهي اشتراكي؟","ما هي باقتي الحالية؟","كم تبقى على الاشتراك؟"]',
  'يمكن معرفة حالة الاشتراك من قسم الاشتراكات/المعلومات المرتبطة بالحساب. يعرض النظام حالة الاشتراك والباقة ودورة الفوترة وتاريخ البداية والانتهاء عند توفرها. لا تعتمد على التخمين؛ إذا لم تظهر البيانات أو كانت متناقضة فحوّل الطلب للدعم.',
  'subscription','الاشتراكات','subscription_status','published','انتهاء الاشتراك,الباقة,تاريخ الانتهاء','generator_owner','powerhub',1,now()
),
(
  'كيف أجدد الاشتراك؟','كيف أجدد اشتراكي في PowerHub؟',
  '["أين أجدد الاشتراك؟","طريقة التجديد","تجديد الباقة"]',
  'التجديد يتم من المسار المالي المعتمد في المنصة، ويجب اختيار الاشتراك/الباقة المطلوب تجديدها ثم توثيق الدفع بالطريقة التي يعرضها النظام. إذا كان المطلوب تغيير الباقة أثناء التجديد أو كانت هناك إضافة مرتبطة بالاشتراك، يجب مراجعة التفاصيل المعروضة قبل اعتماد العملية.',
  'subscription','المالية والتحصيل','subscription_renewal','published','renew,renewal,تجديد الباقة','generator_owner','powerhub',1,now()
),
(
  'كيف أرقّي الباقة؟','كيف أغير باقتي أو أرقّي الاشتراك؟',
  '["أريد ترقية الباقة","كيف أرفع الباقة؟","تغيير الخطة"]',
  'ترقية الاشتراك تتم من مسار الاشتراكات في المنصة وفق الباقات المتاحة في الكتالوج الحالي. بعد اختيار الباقة وحفظ الاشتراك يجب التحقق من تاريخ الانتهاء والحصص والإضافات الناتجة عن التغيير. إذا لم تظهر الباقة المطلوبة، لا تخمّن؛ اطلب من الدعم مراجعة إعدادات الكتالوج.',
  'subscription','الاشتراكات','subscription_upgrade','published','ترقية,upgrade,تغيير الخطة,الخطة','generator_owner','powerhub',1,now()
),
(
  'كيف أضيف مشتركًا؟','كيف أنشئ مشتركًا جديدًا؟',
  '["إضافة مشترك","إنشاء مشترك","تسجيل مشترك جديد"]',
  'استخدم قسم المشتركين لإنشاء سجل مشترك جديد وأدخل بياناته المطلوبة كما يظهرها النموذج. إذا كان الرقم مستخدمًا لمشترك آخر أو رفض النظام الحفظ، لا تنشئ سجلًا بديلًا قبل معالجة سبب التعارض.',
  'subscribers','المشتركين','subscriber_create','published','subscriber,مشترك,عميل,إضافة مشترك','generator_owner','powerhub',1,now()
),
(
  'كيف أبحث عن المشترك؟','كيف أبحث عن مشترك برقم الهاتف؟',
  '["البحث عن المشترك","البحث بالهاتف","هل يقبل +970 و+972؟"]',
  'البحث يدعم تطبيع أرقام الهاتف الفلسطينية بحيث يمكن التعامل مع صيغ شائعة مثل +970 و00970 والصيغ المحلية المعروفة. إذا لم تظهر النتيجة، جرّب الرقم دون مسافات أو أرسل الحالة للدعم إذا كان الرقم موجودًا بحسب البيانات لديك ولا يظهر في البحث.',
  'subscribers','الاستعلامات','subscriber_lookup','published','059,056,+970,+972,00970,رقم الهاتف','generator_owner','powerhub',1,now()
),
(
  'كيف أسجل القراءة الافتتاحية؟','كيف أسجل القراءة الافتتاحية للعداد؟',
  '["القراءة الافتتاحية","تسجيل قراءة بداية","إضافة قراءة افتتاحية"]',
  'توجد آلية لتسجيل القراءة الافتتاحية بشكل فردي أو من خلال الاستيراد الجماعي Excel بحسب واجهة المنصة الحالية. يمكن إرفاق صورة للعداد عندما يدعم النموذج ذلك. التسجيل لا يعني إنشاء فاتورة مباشرة؛ مراجعة واعتماد القراءة منفصلان حسب الحالة.',
  'meter_readings','القراءات','opening_reading','published','opening reading,قراءة بداية,قراءة افتتاحية,Excel','generator_owner','powerhub',1,now()
),
(
  'كيف أتعامل مع القراءات بدون إنترنت؟','هل تعمل القراءات بدون إنترنت؟',
  '["العمل دون إنترنت","Offline","المزامنة بدون إنترنت"]',
  'التطبيق الميداني يدعم تسجيل عمليات القراءة في وضع عدم الاتصال ثم مزامنتها عند عودة الاتصال وفق آلية المزامنة في التطبيق. لا تحاول تكرار العملية يدويًا فقط لأن المزامنة لم تظهر فورًا؛ افحص حالة المزامنة وأعد المحاولة من مسار المزامنة.',
  'field_app','التطبيق الميداني','offline_sync','published','offline,sync,مزامنة,بدون إنترنت','generator_owner','powerhub',1,now()
),
(
  'كيف أوثق دفع الفاتورة؟','كيف أتعامل مع الفاتورة غير المدفوعة؟',
  '["توثيق الدفع","إثبات الدفع","الفاتورة غير مدفوعة"]',
  'عند وجود فاتورة غير مدفوعة، استخدم مسار توثيق الدفع المرتبط بالفاتورة كما يظهر في الاستعلامات/المالية، ثم أرسل إثبات الدفع المطلوب وانتظر المراجعة والاعتماد. لا تعتبر العملية معتمدة لمجرد رفع الإثبات؛ الاعتماد يجب أن يصدر من العملية نفسها.',
  'billing','المالية والتحصيل','payment_documentation','published','دفع,توثيق,إثبات الدفع,غير مدفوعة','generator_owner','powerhub',1,now()
),
(
  'كيف تعمل الرسائل النصية؟','كيف أرسل رسائل SMS من PowerHub؟',
  '["إرسال SMS","الرسائل النصية","رصيد الرسائل"]',
  'الرسائل النصية مرتبطة بحساب الرسائل الخاص بمساحة صاحب المولد. حالة الإرسال الفعلية تعتمد على رصيد الحساب ونتيجة مزود الرسائل. عند ظهور حالة غير مؤكدة لا تعاود الإرسال بشكل متكرر قبل التحقق من الحالة، حتى لا تتسبب في رسائل مكررة.',
  'sms','الرسائل النصية','sms_dispatch','published','SMS,رسائل,رسائل نصية,TweetSMS','generator_owner','powerhub',1,now()
),
(
  'ماذا يحدث عند انخفاض رصيد الرسائل؟','كيف أزيد رصيد SMS؟',
  '["شراء رصيد رسائل","إضافة رسائل","SMS top up"]',
  'يمكن أن تكون زيادة رصيد الرسائل عبر مسار الإضافة/إعادة الشحن المتاح في المنصة، بحسب إعدادات حساب الرسائل والكتالوج الحالي. لا تعتمد على مبلغ أو كمية غير ظاهرة في حسابك؛ إذا لم يظهر خيار الإضافة أو كانت العملية معلقة، اطلب من الدعم المراجعة.',
  'sms','الرسائل النصية','sms_topup','published','topup,recharge,رصيد الرسائل,إضافة رصيد','generator_owner','powerhub',1,now()
),
(
  'كيف أضيف مستخدمًا أو موظفًا؟','كيف أضيف مستخدمًا للحساب؟',
  '["إضافة موظف","إنشاء مستخدم","موظف جديد"]',
  'إدارة المستخدمين تعتمد على دور المستخدم وصلاحيات الحساب. يجب استخدام نموذج إدارة المستخدمين المخصص، واختيار الدور المسموح به، ثم التأكد من حالة الحساب والصلاحيات بعد الحفظ. لا يمكن للمساعد تغيير الصلاحيات بنفسه.',
  'account','إدارة المستخدمين','staff_management','published','موظف,مستخدم,صلاحيات,دور','generator_owner','powerhub',1,now()
),
(
  'ما هي حالات المستخدم؟','ما الفرق بين تنشيط وإيقاف المستخدم؟',
  '["إيقاف مستخدم","تعطيل حساب موظف","تنشيط مستخدم"]',
  'حساب المستخدم يمكن أن يمر بحالات مختلفة مثل نشط أو موقوف/متوقف أو تمت إزالة وصوله بحسب نموذج إدارة المستخدمين. الإيقاف لا يعني بالضرورة حذف السجل، ويمكن إعادة التنشيط عندما تسمح الصلاحيات والسياسة الحالية.',
  'account','إدارة المستخدمين','user_status','published','active,paused,access removed,إيقاف,تنشيط','generator_owner','powerhub',1,now()
),
(
  'متى أحوّل المشكلة إلى الدعم؟','متى أطلب موظف دعم؟',
  '["أريد موظف دعم","المساعد لا يعرف الإجابة","مشكلة غير موجودة في الشرح"]',
  'إذا لم يجد المساعد معلومات موثوقة عن السؤال، أو كانت الحالة حساسة، أو طلبت التواصل مع موظف، سيحوّل المحادثة إلى فريق الدعم مع الاحتفاظ بسؤالك وملخص السياق. لا يفترض بالمساعد اختراع إجراء غير موجود في المنصة.',
  'support',null,'support_handoff','published','موظف,دعم,تصعيد,تحويل للدعم','generator_owner','powerhub',1,now()
),
(
  'هل يستطيع المساعد تنفيذ العمليات المالية؟','هل يمكن للمساعد اعتماد الدفع أو إصدار فاتورة؟',
  '["هل يستطيع البوت تعديل الفاتورة؟","هل يمكنه اعتماد الدفع؟"]',
  'المساعد الذكي مخصص للشرح والاستعلام وإرشادك إلى المسار الصحيح. لا يعتمد عمليات مالية أو يغير بيانات حساسة مباشرة من خلال المحادثة ما لم توجد عملية PowerHub صريحة ومصرح بها ومصممة لذلك. عند الحاجة سيحوّل الحالة إلى المسار التشغيلي أو الدعم.',
  'security',null,'ai_safety','published','اعتماد الدفع,تعديل فاتورة,عملية مالية,البوت','generator_owner','powerhub',1,now()
),
(
  'لماذا قد يطلب المساعد توضيحًا؟','لماذا لا يجيب المساعد مباشرة؟',
  '["لماذا يسألني سؤالًا آخر؟","المساعد طلب توضيح"]',
  'يطلب المساعد التوضيح عندما توجد أكثر من حالة محتملة أو عندما لا تكفي المعلومات الموثوقة لتحديد الإجراء. الهدف هو منع إعطاء تعليمات خاطئة. إذا بقيت الحالة غير واضحة بعد التوضيح، يتم تحويلها للدعم.',
  'support',null,'ai_clarification','published','توضيح,سؤال إضافي,غير واضح','generator_owner','powerhub',1,now()
)
)
SELECT title,primary_question,alternative_questions::jsonb AS alternative_questions,answer,category,
 linked_route,related_operation,status,search_aliases,audience,source,version,published_at,1 AS source_order FROM seed;
INSERT INTO cba_knowledge_seed_payload(title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,source_order)
select title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,2 from (values
('كيف أحذف أو أوقف مشتركًا','كيف أحذف مشترك؟','["حذف مشترك","إزالة مشترك","إلغاء مشترك","تعطيل مشترك"]'::jsonb,'تعامل مع المشترك من قسم المشتركين وفق الإجراءات المتاحة للحساب والصلاحيات. لا تحذف سجلًا إذا كان النظام يعرض بدلًا منه إجراء إيقاف أو تعطيل أو إلغاء؛ استخدم الإجراء الذي يظهره النظام لأن السجل قد يكون مرتبطًا بقراءات وفواتير وتحصيلات. إذا لم يظهر لك إجراء الحذف/الإيقاف أو رفض النظام العملية، راجع الصلاحية وسجل التدقيق أو اطلب من الدعم المراجعة.','subscribers','المشتركين','subscriber_management','published','حذف مشترك,إزالة مشترك,تعطيل مشترك,إلغاء مشترك','generator_owner','powerhub',1,now(),1,1),
('كيف أنشئ فاتورة؟','كيف أعمل فاتورة لمشترك؟','["إنشاء فاتورة","إصدار فاتورة","عمل فاتورة","فاتورة لمشترك"]'::jsonb,'إصدار الفاتورة يتم من المسار المالي بعد توفر القراءة المعتمدة. من قسم المالية والتحصيل اختر إصدار/إنشاء الفاتورة المرتبطة بالقراءة المعتمدة، ثم راجع المبلغ والفترة قبل الاعتماد. في PowerHub لا تُنشأ الفاتورة لمجرد تسجيل القراءة الافتتاحية؛ إصدار الفاتورة مرتبط بمسار القراءة والفوترة المعتمد. بعد الإصدار تظهر الفاتورة في الاستعلامات ويمكن تطبيق مسار إرسالها أو توثيق الدفع بحسب حالتها.','billing','المالية والتحصيل','invoice_create','published','فاتورة,إنشاء فاتورة,إصدار فاتورة,عمل فاتورة','generator_owner','powerhub',1,now(),1,1)
) as v(title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,created_by_user_id,updated_by_user_id);
INSERT INTO cba_knowledge_seed_payload(title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,source_order)
select title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,3 from (values
('كيف أضيف مشتركًا؟','كيف أنشئ مشتركًا جديدًا؟','["إضافة مشترك","إنشاء مشترك","تسجيل مشترك جديد","مشترك جديد"]'::jsonb,'من قسم المشتركين اختر إضافة/إنشاء مشترك، ثم أدخل البيانات المطلوبة وفق الحقول التي تظهر لك واحفظ. بعد الإنشاء راجع بطاقة المشترك للتأكد من حالته وبياناته. لا تنشئ سجلًا مكررًا إذا كان المشترك موجودًا بالفعل؛ استخدم البحث والتعديل بدل إنشاء سجل جديد.','subscribers','المشتركين','subscriber_create','published','إضافة مشترك,إنشاء مشترك,تسجيل مشترك جديد,مشترك جديد','generator_owner','powerhub',1,now(),1,1),
('كيف أعدّل بيانات مشترك؟','كيف أعدل المشترك؟','["تعديل مشترك","تغيير بيانات المشترك","تحديث بيانات مشترك"]'::jsonb,'افتح قسم المشتركين وابحث عن المشترك المطلوب ثم اختر التعديل، غيّر الحقول المسموح بها واحفظ. راجع نتيجة الحفظ قبل مغادرة البطاقة. إذا رفض النظام التعديل، فالسبب قد يكون الصلاحية أو حالة السجل أو ارتباطه بعمليات أخرى.','subscribers','المشتركين','subscriber_update','published','تعديل مشترك,تغيير بيانات المشترك,تحديث بيانات مشترك','generator_owner','powerhub',1,now(),1,1),
('كيف أسجل قراءة العداد؟','كيف أدخل قراءة العداد؟','["تسجيل قراءة","قراءة عداد","إدخال القراءة","قراءة جديدة"]'::jsonb,'من مسار القراءات اختر تسجيل القراءة للمشترك وأدخل القراءة الحالية وفق الحقول الظاهرة، ثم احفظ. في التطبيق الميداني يقتصر المسار على تسجيل قراءة العداد؛ أما اعتماد القراءة والفوترة فيتبعان المسارات المخصصة لهما.','field_app','القراءات','meter_reading_create','published','تسجيل قراءة,قراءة عداد,إدخال القراءة,قراءة جديدة','generator_owner','powerhub',1,now(),1,1),
('كيف أعتمد القراءة؟','كيف أوافق على القراءة؟','["اعتماد قراءة","موافقة على القراءة","قبول القراءة"]'::jsonb,'بعد تسجيل القراءة راجعها من مسار القراءات المخصص للاعتماد، ثم استخدم إجراء الاعتماد المتاح حسب صلاحيتك. لا تعتمد قراءة لم تتم مراجعتها أو إذا كانت البيانات غير صحيحة.','billing','القراءات','meter_reading_approve','published','اعتماد قراءة,موافقة على القراءة,قبول القراءة','generator_owner','powerhub',1,now(),1,1),
('كيف أوثق الدفع؟','كيف أسجل دفعة أو أثبت الدفع؟','["توثيق الدفع","إثبات الدفع","تسجيل دفعة","دفع فاتورة"]'::jsonb,'من المالية والتحصيل أو الاستعلامات، افتح الفاتورة غير المسددة واختر توثيق الدفع، ثم أكمل بيانات الدفع المطلوبة. لا تعتبر العملية ناجحة إلا إذا ظهر نجاح الحفظ وتغيّرت حالة الفاتورة وفقًا لذلك.','billing','المالية والتحصيل','payment_documentation','published','توثيق الدفع,إثبات الدفع,تسجيل دفعة,دفع فاتورة','generator_owner','powerhub',1,now(),1,1),
('كيف أجدد اشتراك المنصة؟','كيف أجدد اشتراكي؟','["تجديد الاشتراك","تمديد الاشتراك","Renew subscription"]'::jsonb,'تجديد اشتراك صاحب المولد يتم من مسار المالية والتحصيل/إدارة الاشتراك وفق الصلاحيات والباقات المتاحة. راجع الباقة ومدة التجديد ثم أكمل مسار الدفع والاعتماد. لا يتم إنشاء فاتورة جديدة لمجرد القراءة الافتتاحية.','subscription','المالية والتحصيل','subscription_renew','published','تجديد الاشتراك,تمديد الاشتراك,Renew subscription','generator_owner','powerhub',1,now(),1,1),
('كيف أرسل رسالة لمشترك؟','كيف أرسل رسالة SMS لمشترك؟','["إرسال رسالة","SMS للمشترك","رسالة للمشترك"]'::jsonb,'من نظام الرسائل اختر المشترك المطلوب، ثم أنشئ الرسالة أو استخدم القالب المناسب وتحقق من رقم المستلم قبل الإرسال. يجب أن يذهب الرابط إلى رقم المستلم الصحيح، ولا تعِد الإرسال تلقائيًا عند فشل غير واضح قبل التحقق من حالة الرسالة.','messaging','المراسلات','message_send','published','إرسال رسالة,SMS للمشترك,رسالة للمشترك','generator_owner','powerhub',1,now(),1,1),
('كيف أنشئ دورة رسالة مجدولة؟','كيف أرسل رسالة كل خميس أو بداية كل شهر؟','["رسالة دورية","رسالة مجدولة","كل خميس","بداية الشهر","دورة رسائل"]'::jsonb,'من نظام الرسائل اختر إنشاء دورة مجدولة، وحدد هل هي دورية متكررة أو غير دورية، ثم اختر الجدول مثل كل خميس أو يوم 2 من كل شهر، وحدد القالب والمستلمين. راجع المعاينة والجدول قبل التفعيل.','messaging','المراسلات','scheduled_message_cycle_create','published','رسالة دورية,رسالة مجدولة,كل خميس,بداية الشهر,دورة رسائل','generator_owner','powerhub',1,now(),1,1),
('كيف أضيف مستخدمًا أو أعدل صلاحياته؟','كيف أنشئ مستخدمًا وأعطيه صلاحية؟','["إضافة مستخدم","إنشاء مستخدم","تعديل الصلاحيات","صلاحيات المستخدم"]'::jsonb,'من إدارة المستخدمين اختر إنشاء المستخدم أو افتح مستخدمًا قائمًا للتعديل، ثم حدد نوع المستخدم والصلاحيات المتاحة واحفظ. الصلاحيات تعتمد على الدور والخطة وحالة الحساب، ولا يمكن للمساعد تنفيذ تغيير الصلاحيات نيابة عنك.','users','إدارة المستخدمين','user_create_update','published','إضافة مستخدم,إنشاء مستخدم,تعديل الصلاحيات,صلاحيات المستخدم','generator_owner','powerhub',1,now(),1,1),
('كيف أرقّي باقة أو أضيف إضافة؟','كيف أرقّي الخطة أو أضيف Add-on؟','["ترقية الباقة","ترقية الخطة","إضافة Add-on","إضافة خدمة"]'::jsonb,'من إدارة اشتراك صاحب المولد/طلبات الترقية راجع الباقات والإضافات المتاحة ثم اختر الترقية أو الإضافة المناسبة. الإضافات مستقلة عن تاريخ انتهاء الباقة الأساسية وفق قواعد الاشتراك المعتمدة، ويجب مراجعة السعر والمدة قبل التأكيد.','subscription','إدارة الاشتراك','subscription_upgrade_addon','published','ترقية الباقة,ترقية الخطة,إضافة Add-on,إضافة خدمة','generator_owner','powerhub',1,now(),1,1)
) as v(title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,created_by_user_id,updated_by_user_id);
DO $payload$
BEGIN
 IF (SELECT count(*) FROM cba_knowledge_seed_payload)<>28
 OR (SELECT count(DISTINCT primary_question) FROM cba_knowledge_seed_payload)<>27
 OR (SELECT count(*) FROM (SELECT primary_question FROM cba_knowledge_seed_payload GROUP BY primary_question HAVING count(*)>1) d)<>1
 OR (SELECT count(*) FROM cba_knowledge_seed_payload WHERE primary_question='كيف أنشئ مشتركًا جديدًا؟')<>2
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_PAYLOAD_COUNT_OR_DUPLICATE'; END IF;
END $payload$;
-- Original migrations use insert-if-absent in chronological order.
-- Keep the first historical version of the repeated question.
CREATE TEMP TABLE cba_knowledge_seed_effective ON COMMIT DROP AS
SELECT DISTINCT ON (primary_question) title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,source_order
FROM cba_knowledge_seed_payload ORDER BY primary_question,source_order;
DO $dedup$ BEGIN
 IF (SELECT source_order FROM cba_knowledge_seed_effective WHERE primary_question='كيف أنشئ مشتركًا جديدًا؟')<>1
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_PRECEDENCE_MISMATCH'; END IF;
END $dedup$;

-- Transaction-local installer: the caller supplies an existing approved author.
-- Existing questions are preserved; explicit content parity is checked separately.
CREATE FUNCTION pg_temp.cba_install_knowledge_seed(p_author_id bigint)
RETURNS integer LANGUAGE plpgsql SECURITY INVOKER AS $seed$
DECLARE inserted_count integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable seed only'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.users u WHERE u.id=p_author_id
  AND u.role='admin' AND u.account_status='active' AND u.platform_role IN ('platform_owner','platform_admin'))
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_AUTHOR_REQUIRED'; END IF;
 INSERT INTO public.chat_knowledge_articles(title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at,created_by_user_id,updated_by_user_id)
 SELECT p.title,p.primary_question,p.alternative_questions,p.answer,p.category,p.linked_route,p.related_operation,p.status,p.search_aliases,p.audience,p.source,p.version,p.published_at,p_author_id,p_author_id
 FROM pg_temp.cba_knowledge_seed_effective p
 WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a WHERE a.primary_question=p.primary_question);
 GET DIAGNOSTICS inserted_count=ROW_COUNT;
 RETURN inserted_count;
END $seed$;

-- Use the existing A2 disposable fixture author, not a fabricated production identity.
DO $verify$
DECLARE author_id bigint; missing_count integer; inserted_count integer;
BEGIN
 SELECT u.id INTO STRICT author_id FROM public.users u WHERE u.email='cba-a2-queue@example.invalid'
 AND u.role='admin' AND u.account_status='active' AND u.platform_role='platform_admin';
 SELECT count(*) INTO missing_count FROM pg_temp.cba_knowledge_seed_effective p
 WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a WHERE a.primary_question=p.primary_question);
 IF missing_count<>27 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_CLEAN_FIXTURE_REQUIRED'; END IF;
 inserted_count:=pg_temp.cba_install_knowledge_seed(author_id);
 IF inserted_count<>27 OR pg_temp.cba_install_knowledge_seed(author_id)<>0
 OR (SELECT count(*) FROM public.chat_knowledge_articles a JOIN pg_temp.cba_knowledge_seed_effective p
 ON p.primary_question=a.primary_question)<>27
 OR EXISTS(SELECT 1 FROM pg_temp.cba_knowledge_seed_effective p
 WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a
 WHERE a.primary_question=p.primary_question AND a.created_by_user_id=author_id AND a.updated_by_user_id=author_id
 AND ROW(a.title,a.alternative_questions,a.answer,a.category,a.linked_route,a.related_operation,a.status,a.search_aliases,a.audience,a.source,a.version)
 IS NOT DISTINCT FROM ROW(p.title,p.alternative_questions,p.answer,p.category,p.linked_route,p.related_operation,p.status,p.search_aliases,p.audience,p.source,p.version)))
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_INSTALL_OR_REPLAY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_KNOWLEDGE_SEED_CANDIDATE_PASS source_rows=28 unique_rows=27 replay=0; disposable author only; production bootstrap remains open';
END $verify$;
DROP FUNCTION pg_temp.cba_install_knowledge_seed(bigint);
