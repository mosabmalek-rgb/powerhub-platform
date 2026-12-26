-- Explicit reference-data projection, never a general data dump.
-- Used on the migration-replay clone before any synthetic business fixtures,
-- and as a temporary view in the independently restored disposable database.
SELECT jsonb_build_object(
 'format','powerhub-cba-reference-seed-v1',
 'catalog',(SELECT jsonb_build_object('setting_key',p.setting_key,'is_enabled',p.is_enabled,
   'value',p.value,'message',p.message)
   FROM public.platform_settings p WHERE p.setting_key='subscription_package_catalog'),
 'features',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'feature_key',f.feature_key,'name',f.name,'description',f.description,'category',f.category,
   'feature_type',f.feature_type,'limit_type',f.limit_type,'enforcement_mode',f.enforcement_mode,
   'is_active',f.is_active,'sort_order',f.sort_order) ORDER BY f.feature_key)
   FROM public.feature_catalog f),'[]'::jsonb),
 'policies',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'package_code',p.package_code,'feature_key',p.feature_key,'policy',p.policy,
   'default_limit',p.default_limit,'limit_mode',p.limit_mode,'source',p.source)
   ORDER BY p.package_code,p.feature_key)
   FROM public.package_feature_policies p),'[]'::jsonb)
,
 'supportCategories',coalesce((SELECT jsonb_agg(jsonb_build_object('code',p.code,'name',p.name,'description',p.description,'default_first_response_minutes',p.default_first_response_minutes,'default_resolution_minutes',p.default_resolution_minutes,'is_active',p.is_active,'sort_order',p.sort_order) ORDER BY p.code) FROM public.chat_support_categories p),'[]'::jsonb),
 'supportSla',coalesce((SELECT jsonb_agg(jsonb_build_object('priority',p.priority,'multiplier',p.multiplier) ORDER BY p.priority) FROM public.chat_support_sla_policies p),'[]'::jsonb),
 'supportSettings',coalesce((SELECT jsonb_agg(jsonb_build_object('id',p.id,'auto_close_after_minutes',p.auto_close_after_minutes,'reopen_window_minutes',p.reopen_window_minutes) ORDER BY p.id) FROM public.chat_support_settings p),'[]'::jsonb),
 'supportTags',coalesce((SELECT jsonb_agg(jsonb_build_object('code',p.code,'name',p.name,'color',p.color,'is_active',p.is_active) ORDER BY p.code) FROM public.chat_support_tags p),'[]'::jsonb),
 'supportQuickReplies',coalesce((SELECT jsonb_agg(jsonb_build_object('category_code',p.category_code,'shortcut',p.shortcut,'title',p.title,'body',p.body,'is_active',p.is_active) ORDER BY p.shortcut) FROM public.chat_support_quick_replies p),'[]'::jsonb),
 'smsPlans',coalesce((SELECT jsonb_agg(jsonb_build_object('code',p.code,'name',p.name,'description',p.description,'included_messages',p.included_messages,'is_active',p.is_active) ORDER BY p.code) FROM public.platform_sms_plans p),'[]'::jsonb)
,
 -- Restricted, source-reviewed private bootstrap projections. No arbitrary JSON,
 -- actor IDs, tokens, credentials, or environment-specific configuration.
 'aiDefaults',(SELECT jsonb_build_object('id',a.id,'enabled',a.enabled,'model',a.model,
   'min_retrieval_score',a.min_retrieval_score,'max_articles',a.max_articles,
   'max_history_messages',a.max_history_messages,'handoff_on_unknown',a.handoff_on_unknown)
   FROM private.chat_ai_settings a WHERE a.id=true),
 'supportCapability',coalesce((SELECT jsonb_agg(jsonb_build_object('platform_role',p.platform_role,
   'capability',p.capability,'is_allowed',p.is_allowed) ORDER BY p.platform_role,p.capability)
   FROM private.platform_capability_policies p),'[]'::jsonb)
,
 -- Only reviewed global reference settings, not the deployment-specific public URL.
 'globalSettings',coalesce((SELECT jsonb_agg(jsonb_build_object('setting_key',p.setting_key,
   'is_enabled',p.is_enabled,'value',p.value,'message',p.message) ORDER BY p.setting_key)
   FROM public.platform_settings p WHERE p.setting_key IN ('payment_documentation','public_plan_visibility')),'[]'::jsonb)
) AS payload;
