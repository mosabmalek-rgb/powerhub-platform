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
) AS payload;
