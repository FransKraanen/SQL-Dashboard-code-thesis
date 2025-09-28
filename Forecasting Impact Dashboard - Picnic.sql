-- Step 1: Make a distinction between the promotion_types
SET
  date_range_from_yyyyww = 202401;

WITH
  parameters AS (
                SELECT *
                -- Explanation of parameters:
                -- Step 7: mover categories
                -- slow_mover_qty_wk: maximum weekly sales quantity for a product to be classified as a slow mover
                -- medium_mover_qty_wk: maximum weekly sales quantity for a product to be classified as a medium mover
                -- Step 11: lost margin calculation
                -- conversion_ratio: ratio of actual sales after clicking/adding a product to the basket
                -- Step 14C: transport handling costs
                -- transport_time_repl_buffer_and_back: time (in seconds) to transport products from replenishment area to buffer and back
                -- fill_rate_rc_buffer_to_repl: fill rate of rolling carts used to transport products between buffer and replenishment area
                -- volume_rc: volume (in cubic meters) of a rolling cart (take into account that the volume of an area is not 100% optimised), currently 0,9248 m3 * 0,9 = 0,83232 m3
                -- salary_cost_shopper: hourly salary cost in € of a shopper (including on costs)
                -- Step 15C: space costs
                -- storage_cost_eur_m3_hour: storage cost per cubic meter per hour in the buffer area

                FROM (VALUES (
                               10,
                               100,
                               0.7,
                               120,
                               0.3333,
                               0.8323,
                               17.85,
                               0.0372,
                               0.10)) AS t(slow_mover_qty_wk, medium_mover_qty_wk,
                                           conversion_ratio,
                                           transport_time_repl_buffer_and_back,
                                           fill_rate_rc_buffer_to_repl,
                                           volume_rc,
                                           salary_cost_shopper,
                                           storage_cost_eur_m3_hour,
                                           cost_of_unavailible_per_case)
                ),

  promotion_type_article_level AS (
                SELECT DISTINCT
                  COALESCE(ppi.picnic_article_id__c, 'Unknown')                AS article_id,
                  pro.prp_promotion_id__c                                      AS prp_promotion_id,
                  CASE
                    WHEN
                      MIN_BY(ca.campaign_mechanism__c, ppi.article_quantity__c) = 'Regular Weekly' AND
                      IS_INTEGER(
                        TRY_TO_NUMBER(
                          MIN_BY(ppi.purchase_discount_comment__c, ppi.article_quantity__c)))
                      THEN 'ITM supplier-funded'
                    WHEN
                      MIN_BY(ca.campaign_mechanism__c, ppi.article_quantity__c) = 'Regular Weekly' AND
                      MIN_BY(ppi.sku_gtin_overwrite__c, ppi.article_quantity__c) IS NOT NULL
                      THEN 'SysU supplier-funded'
                    WHEN MIN_BY(ppi.forecasting_comment__c, ppi.article_quantity__c) =
                         'Promo extension'
                      THEN 'Extended'
                    WHEN MIN_BY(ppi.forecasting_comment__c, ppi.article_quantity__c) =
                         'Promo clearing'
                      THEN 'Clearing'
                    WHEN MIN_BY(pg.prp_promotion_group_id__c, ppi.article_quantity__c) IN (
                                                                                           '2daf66bb-2922-4e85-8f10-e10f7b102830',
                                                                                           '6a30e9c2-8b22-4766-9fbf-2a0fb2942349'
                      )
                      THEN 'Antiwaste'
                    WHEN MIN_BY(ca.id, ppi.article_quantity__c) = '701W600001CbXZOIA3'
                      THEN 'Targeted: replacers'
                    WHEN MIN_BY(ca2.id, ppi.article_quantity__c) = '701W600000eHa3HIAS'
                      THEN 'Targeted: activation'
                    WHEN MIN_BY(pro.prp_promotion_id__c, ppi.article_quantity__c) =
                         '0a976b32-f056-492c-92b7-28541b19b42b'
                      THEN 'Short term unavailability'
                    WHEN MIN_BY(pro.prp_promotion_id__c, ppi.article_quantity__c) =
                         '951ff586-b8f8-4f8f-920a-d9227dc3fe7a'
                      THEN 'Long term unavailability'
                    WHEN
                      MIN_BY(ca.campaign_mechanism__c, ppi.article_quantity__c) = 'Regular Weekly' AND
                      MIN_BY(ppi.forecasting_comment__c, ppi.article_quantity__c) IS NULL
                      THEN 'Self-funded'
                    ELSE 'Other'
                  END                                                          AS promotion_type,
                  CASE
                    WHEN promotion_type = 'ITM supplier-funded'  THEN 1
                    WHEN promotion_type = 'SysU supplier-funded' THEN 2
                    WHEN promotion_type = 'Self-funded'          THEN 3
                    WHEN promotion_type = 'Extended'             THEN 4
                    WHEN promotion_type = 'Clearing'             THEN 5
                    ELSE 6
                  END                                                          AS promotion_type_priority,
                  -- for same article id we created PPI on all SU, and set a forecast different from 0 only on SU with qty 1
                  MIN_BY(ppi.contracted_cu_volume__c, ppi.article_quantity__c) AS contracted_cu_volume,
                  MIN_BY(ppi.promotion_start_week__c, ppi.article_quantity__c) AS promo_start_key_week
                FROM meltano_salesforce.promotion__c AS pro
                  LEFT JOIN meltano_salesforce.picnic_promotion_item__c AS ppi
                            ON ppi.promotion__c = pro.id
                  INNER JOIN meltano_salesforce.promotion_group__c AS pg
                             ON pg.id = pro.promotion_group__c
                  INNER JOIN meltano_salesforce.campaign AS ca
                             ON ca.id = pg.campaign__c
                  LEFT JOIN meltano_salesforce.campaign AS ca2
                            ON ca.parentid = ca2.id
                WHERE ppi.isdeleted = FALSE
                  AND pg.isdeleted = FALSE
                  AND pro.isdeleted = FALSE
                GROUP BY COALESCE(ppi.picnic_article_id__c, 'Unknown'), prp_promotion_id
                ),

  -- Intermediate Step: This CTE is created to add the site granularity for CTE with difficulties joining on site level
  fc_names AS (
                SELECT DISTINCT
                  site_local_id
                FROM dim.dm_site
                WHERE site_type IN ('FC')
                ),

  -- Step 2: Create column temperature zone and bbd. Granularity: article_id, key_week.
  historical_promo_article_week AS (
                SELECT DISTINCT
                  pta.article_id, -- primary_key
                  dd.key_week,    -- primary_key
                  pta.promotion_type,
                  pta.prp_promotion_id,
                  dma.art_temperature_zone,
                  dma.art_freshness_guarantee_supplier_day_count -
                  dma.art_freshness_guarantee_store_day_count AS best_before_date
                FROM promotion_type_article_level AS pta
                  INNER JOIN dim.dm_promotion AS dp
                             ON dp.promotion_id = pta.prp_promotion_id
                  INNER JOIN dim.dm_date AS dd
                             ON dd.date BETWEEN dp.promo_activation_date AND dp.promo_termination_date
                  INNER JOIN dim.dm_article AS dma
                             ON dma.article_id = pta.article_id
                WHERE pta.promotion_type IN
                      ('SysU supplier-funded', 'ITM supplier-funded', 'Self-funded')
                ),

  -- Step 3: Identify sequences of consecutive promotion weeks per article
  promo_week_rank_intermediate AS (
                SELECT DISTINCT
                  hpaw.key_week,
                  hpaw.article_id,
                  -- Create a "group" identifier by subtracting row number from the week.
                  -- This helps to detect gaps between weeks (i.e., breaks in consecutive promotions).
                  -- Consecutive weeks will have the same (key_week - row_number) value.
                  hpaw.key_week - ROW_NUMBER(
                                  ) OVER (
                      PARTITION BY hpaw.article_id -- Restart row_number for each article
                      ORDER BY hpaw.key_week -- Order weeks to detect consecutive ones
                      ) AS grp
                FROM historical_promo_article_week AS hpaw
                ),

  -- Step 4: Assign a promo week rank within each consecutive promotion group
  promo_week_rank AS (
                SELECT
                  -- Synthetic key combines article_id and group to identify each promo sequence
                  article_id || '|' || grp AS campaign_synthetic_key,
                  article_id,
                  key_week,
                  -- Rank the weeks within each group (e.g., 1st, 2nd, 3rd week of a promo sequence)
                  DENSE_RANK(
                  ) OVER (
                    PARTITION BY article_id, grp -- Restart rank within each article and group
                    ORDER BY key_week -- Rank based on week order
                    )                      AS promo_week_rank
                FROM promo_week_rank_intermediate
                ),

  -- Step 5: Filter only promo_week_rank = 1 and identify promo_start_week as a column
  promo_first_week_date AS (
                SELECT DISTINCT
                  pwr.article_id,
                  pwr.key_week AS promo_start_week,
                  dd.promo_week_start_date, -- the date of the monday of promo_start_week
                  promo_week_rank
                FROM promo_week_rank AS pwr
                  INNER JOIN dim.dm_date AS dd
                             ON dd.key_week = pwr.key_week
                WHERE pwr.promo_week_rank = 1
                ),

  -- Step 6: Identify the 4 key_week immediately before the start of the promo week
  pre_promo_weeks AS (
                SELECT DISTINCT
                  pfwd.article_id,
                  da.key_article,
                  pfwd.promo_start_week,
                  pfwd.promo_week_start_date,
                  dd.key_week AS pre_key_week
                FROM promo_first_week_date AS pfwd
                  INNER JOIN dim.dm_date AS dd
                             ON dd.promo_week_start_date BETWEEN
                               DATEADD('week', -4, pfwd.promo_week_start_date)
                               AND DATEADD('week', -1, pfwd.promo_week_start_date)
                  INNER JOIN dim.dm_article AS da
                             ON da.article_id = pfwd.article_id
                ),

  -- Step 7: Pull & aggregate the four-week pre-promo sales in one go, make sure only regular sales exist
  promo_period_4weeks_ago AS (
                SELECT
                  ppw.article_id,
                  ppw.promo_start_week,

                  -- ppw.pre_key_week,
                  SUM(ftl.post_del_regular_qty) AS total_regular_qty_4_weeks_before_promo,
                  SUM(ftl.post_del_regular_qty) / NULLIF(
                    COUNT(DISTINCT CASE WHEN ftl.post_del_regular_qty > 0 THEN ppw.pre_key_week END),
                    0)                          AS weekly_regular_qty_4_weeks_before_promo, -- dividing the total 4 week regular_sales by the amount of weeks that had at least 1 sale, and making sure that if the amount of sales is 0 the output is null zo dividing by zero won't show an error but just zero
                  CASE
                    WHEN COALESCE(SUM(ftl.post_del_regular_qty) / NULLIF(COUNT(DISTINCT CASE
                                                                                          WHEN ftl.post_del_regular_qty > 0
                                                                                            THEN ppw.pre_key_week
                                                                                        END), 0), 0) =
                         0                                                THEN 'No Mover'
                    WHEN COALESCE(SUM(ftl.post_del_regular_qty) / NULLIF(COUNT(DISTINCT CASE
                                                                                          WHEN ftl.post_del_regular_qty > 0
                                                                                            THEN ppw.pre_key_week
                                                                                        END), 0),
                                  0) <= ANY_VALUE(pa.slow_mover_qty_wk)   THEN 'Slow Mover'
                    WHEN COALESCE(SUM(ftl.post_del_regular_qty) / NULLIF(COUNT(DISTINCT CASE
                                                                                          WHEN ftl.post_del_regular_qty > 0
                                                                                            THEN ppw.pre_key_week
                                                                                        END), 0),
                                  0) <= ANY_VALUE(pa.medium_mover_qty_wk) THEN 'Medium Mover'
                    ELSE 'Fast Mover'
                  END                           AS mover_category
                FROM pre_promo_weeks AS ppw
                  LEFT JOIN dim.ft_deliveryline AS ftl
                            ON ppw.key_article = ftl.key_article
                              AND ppw.pre_key_week = ftl.key_delivery_week
                              AND ftl.post_del_regular_qty > 0
                  CROSS JOIN parameters AS pa
                WHERE ppw.promo_start_week > $date_range_from_yyyyww
                GROUP BY ppw.article_id,
                         ppw.promo_start_week
                ),

  -- Step 8: Determine if a product is a regular sold product, if it is a temporary product (e.g. bbq-products) or a In/Out (single for promo) product
  product_assortment_continuity AS (
                SELECT
                  pn_article_id__c AS article_id,
                  CASE
                    WHEN cm_comment_short__c ILIKE '%promo%' THEN 'In/Out'
                    WHEN cm_comment_short__c ILIKE '%temp%'  THEN 'Temporary'
                    ELSE 'Regular'
                  END              AS assortment_continuity
                FROM meltano_salesforce.product2
                ),

  -- Step 9: Check if the promo-article was orderable during the promo week or not, e.g. For each promo, did we see at least one non-promo PO in its four pre-promo weeks?
  orderability AS (
                SELECT
                  ppw.article_id,
                  ppw.promo_start_week
                FROM pre_promo_weeks AS ppw
                  -- join into purchase orders (non-promo only)
                  LEFT JOIN dim.ft_purchase_order_line AS fpol
                            ON fpol.key_article = ppw.key_article
                  LEFT JOIN dim.dm_purchase_order AS dpo
                            ON dpo.key_purchase_order = fpol.key_purchase_order
                  LEFT JOIN dim.dm_order_group AS ogi
                            ON ogi.key_order_group = fpol.key_order_group
                  LEFT JOIN dim.dm_date AS dd
                            ON dd.key_date = fpol.key_purchase_order_received_date
                WHERE ogi.order_group_id NOT LIKE '%promo%' -- exclude promo orders
                  AND dpo.po_cancelled_time IS NULL
                  -- only consider orders that fall between 4 weeks before and 1 week after the start of the promo
                  AND dd.date BETWEEN DATEADD('week', -4, ppw.promo_week_start_date)
                  AND DATEADD('week', +1, ppw.promo_week_start_date)
                GROUP BY ppw.article_id,
                         ppw.promo_start_week
                ),

  -- Intermediate Step: Setting boundaries for promo campaigns (first and last week), used in several CTEs below
  campaign_first_and_last_week AS (
                SELECT
                  pwr.article_id,
                  pwr.campaign_synthetic_key,
                  fcn.site_local_id,
                  MIN(pwr.key_week) AS first_week_of_promo_campaign,
                  MAX(pwr.key_week) AS last_week_of_promo_campaign
                FROM promo_week_rank AS pwr
                  CROSS JOIN fc_names AS fcn
                  INNER JOIN historical_promo_article_week AS hpaw
                             ON hpaw.article_id = pwr.article_id
                               AND hpaw.key_week = pwr.key_week
                               AND hpaw.promotion_type IN ('SysU supplier-funded', 'ITM supplier-funded')
                GROUP BY pwr.article_id, pwr.campaign_synthetic_key, fcn.site_local_id
                ),

  -- Step 10.1 : Count the amount of unavailable events tracked by the application
  customer_article_promo_sale AS (
                SELECT DISTINCT
                  fto.key_article,
                  fto.key_order_week,
                  fto.key_customer
                FROM dim.ft_orderline AS fto
                  INNER JOIN dim.dm_order dmo
                             ON fto.key_order = dmo.key_order
                  INNER JOIN dim.dm_customer AS dc
                             ON dc.key_customer = fto.key_customer
                WHERE dmo.order_actual = 'yes'
                  AND dc.cust_internal = 'no'
                  AND post_del_promo_qty > 0
                ),

  -- Step 10.2 : -- Calculate unavailability using app events
  number_unavailable_customers_using_app_events AS (
                SELECT DISTINCT
                  da.article_id,
                  dd.key_week,
                  -- cflw.campaign_synthetic_key,
                  fcn.site_local_id,
                  COUNT(DISTINCT ue.key_customer) AS number_of_unavailable_customers
                FROM dim.ft_unavailability_events AS ue
                  CROSS JOIN fc_names AS fcn
                  INNER JOIN dim.dm_date AS dd
                             ON dd.key_date = ue.key_event_date
                  INNER JOIN dim.dm_article AS da
                             ON da.key_article = ue.key_article
                  LEFT JOIN campaign_first_and_last_week AS cflw
                            ON da.article_id = cflw.article_id
                              AND fcn.site_local_id = cflw.site_local_id
                              AND
                               dd.key_week BETWEEN cflw.first_week_of_promo_campaign AND cflw.last_week_of_promo_campaign
                  LEFT JOIN customer_article_promo_sale AS caps
                            ON caps.key_order_week = dd.key_week
                              AND caps.key_customer = ue.key_customer
                              AND caps.key_article = ue.key_article
                WHERE caps.key_article IS NULL -- if customer bought article that week don't count customer unav event as lost sales
                GROUP BY da.article_id, fcn.site_local_id, dd.key_week
                ),

  -- Step 11: KPI: Lost Margin: Compute promo‐only deliveries & “commonality” = promo_qty / #deliveries & calculate week unavailable qty
  kpi_lost_margin_cost AS (
                SELECT
                  dma.article_id,
                  -- fto.key_order_week,
                  cflw.campaign_synthetic_key,
                  cflw.site_local_id,
                  COUNT(DISTINCT fto.key_delivery)                                 AS number_of_deliveries_containing_promo_article,
                  DIV0NULL(SUM(fto.post_del_promo_qty),
                           number_of_deliveries_containing_promo_article)          AS commonality,
                  COALESCE(MAX((uap.number_of_unavailable_customers) *
                               (pa.cost_of_unavailible_per_case)),
                           0)                                                      AS reputational_cost_of_unavailibility_eur,
                  COALESCE(
                    ROUND(MAX(uap.number_of_unavailable_customers) * commonality * ANY_VALUE(pa.conversion_ratio), 0),
                    0)                                                             AS campaign_unavailable_qty,
                  SUM(fto.post_del_promo_qty)                                      AS campaign_art_promo_sales_qty,
                  COALESCE(SUM(fto.supplier_promo_contribution_amount), 0)         AS campaign_art_supplier_contribution_eur,
                  SUM(fto.front_margin_promo)                                      AS campaign_art_promo_front_margin_eur,
                  campaign_art_promo_front_margin_eur +
                  campaign_art_supplier_contribution_eur                           AS campaign_art_promo_gross_margin_eur,
                  DIV0NULL(campaign_art_promo_gross_margin_eur,
                           campaign_art_promo_sales_qty)                           AS campaign_art_promo_gross_margin_per_item_eur,
                  ROUND(campaign_unavailable_qty * campaign_art_promo_gross_margin_per_item_eur,
                        1)                                                         AS campaign_art_lost_margin_eur, --> unconstrained demand (campaign total)
                  DIV0NULL(campaign_art_lost_margin_eur, campaign_unavailable_qty) AS campaign_art_lost_margin_per_item_eur
                FROM campaign_first_and_last_week AS cflw
                  INNER JOIN dim.dm_article AS dma
                             ON dma.article_id = cflw.article_id
                  INNER JOIN dim.ft_orderline AS fto
                             ON fto.key_article = dma.key_article
                               AND
                                fto.key_order_week BETWEEN cflw.first_week_of_promo_campaign AND cflw.last_week_of_promo_campaign
                  INNER JOIN dim.dm_site AS dms
                             ON fto.key_fc = dms.key_site
                               AND dms.site_local_id = cflw.site_local_id
                               AND dms.site_type = 'FC'
                  INNER JOIN dim.dm_order AS do
                             ON do.key_order = fto.key_order
                  INNER JOIN dim.dm_customer AS dc
                             ON dc.key_customer = fto.key_customer
                  LEFT JOIN number_unavailable_customers_using_app_events AS uap
                            ON uap.article_id = dma.article_id
                              AND uap.key_week = fto.key_order_week
                              AND uap.site_local_id = cflw.site_local_id
                  INNER JOIN historical_promo_article_week AS hpaw
                             ON hpaw.key_week = fto.key_order_week
                               AND hpaw.article_id = dma.article_id
                  CROSS JOIN parameters AS pa
                WHERE dc.cust_internal = 'no'
                  AND do.order_actual = 'yes'
                  AND fto.post_del_promo_qty > 0
                  AND fto.key_order_week >= $date_range_from_yyyyww
                GROUP BY dma.article_id, cflw.campaign_synthetic_key, cflw.site_local_id --, fto.key_order_week
                ),

  -- Step 12 KPI: Promo Extension Costs of 'Extended promo' - calculating part 1 the extra costs related to the extension which was a consequence of a bad forecast with much over-stock. Part 2 the clearing cost which is also a promo extension will be determined later.
  -- Step 12 A: links non-promo purchase orders to articles and identifies their corresponding key weeks, while excluding canceled orders and promo-related ones
  regular_purchase_order AS (
                SELECT DISTINCT
                  -- pol.key_article,
                  dma.article_id,
                  ds.site_local_id,
                  dmd.key_week
                FROM dim.ft_purchase_order_line AS pol
                  INNER JOIN dim.dm_date AS dmd
                             ON pol.key_purchase_order_received_date = dmd.key_date
                  INNER JOIN dim.dm_purchase_order AS dpo
                             ON dpo.key_purchase_order = pol.key_purchase_order
                  INNER JOIN dim.dm_order_group AS og
                             ON og.key_order_group = pol.key_order_group
                  INNER JOIN dim.dm_article AS dma
                             ON pol.key_article = dma.key_article
                  INNER JOIN dim.dm_site AS ds
                             ON pol.key_site = ds.key_site
                WHERE og.order_group_id NOT LIKE '%promo%' -- non‑promo POs only
                  AND dpo.po_cancelled_time IS NULL
                ),

  -- Step 12 B: the extension cut_off_week refers to the last week until which all extension promo costs are the consequence of promotional forecast errors. This can be when a new PO of art.X is placed after a promo art.X or if a complete new promotion took place of product X.
  extension_and_clearing_cutoff_week AS (
                SELECT
                  cflw.article_id,
                  cflw.campaign_synthetic_key,
                  cflw.site_local_id,
                  ANY_VALUE(cflw.first_week_of_promo_campaign)                     AS first_week_of_promo_campaign,
                  ANY_VALUE(cflw.last_week_of_promo_campaign)                      AS last_week_of_promo_campaign,
                  MIN(pwr.key_week)                                                AS next_promo_week,              --> supplier funded promo is same for all site
                  MIN(rpo.key_week)                                                AS next_po_week,                 --> per site
                  MIN(fpol.key_purchase_order_inbound_date)                        AS next_regular_po_inbound_date, --> per site
                  -- CURRENT_DATE + 1000 --> if a next promo_week or po_week does not exist we take a very big range +1000 to make sure all extension/waste costs are captured
                  LEAST(
                    COALESCE(next_promo_week, (public.f_get_key_week(CURRENT_DATE + 1000, 'UTC'))),
                    COALESCE(next_po_week, (public.f_get_key_week(CURRENT_DATE + 1000, 'UTC')))
                  )                                                                AS extension_and_clearing_cutoff_week,
                  LEAST(
                    COALESCE(next_promo_week,
                             (public.f_get_key_week(CURRENT_DATE + 1000, 'UTC')))) AS in_out_waste_cut_off_week
                FROM campaign_first_and_last_week AS cflw
                  -- enumerate future promo weeks (not site-specific)
                  LEFT JOIN promo_week_rank AS pwr
                            ON pwr.article_id = cflw.article_id
                              AND pwr.key_week > cflw.last_week_of_promo_campaign
                  -- resolve the article's key and the last supplier funded week boundary
                  INNER JOIN dim.dm_article AS dma
                             ON cflw.article_id = dma.article_id
                  INNER JOIN dim.dm_week AS dmw
                             ON dmw.key_week = cflw.last_week_of_promo_campaign
                  -- inbound PO lines after the supplier funded campaign closes (per site)
                  INNER JOIN dim.ft_purchase_order_line AS fpol
                             ON fpol.key_article = dma.key_article
                               AND public.f_key_date_to_date(fpol.key_purchase_order_inbound_date) >
                                   dmw.week_start_date + 6
                  -- site-aware regular (non-promo) POs after the supplier funded campaign
                  LEFT JOIN regular_purchase_order AS rpo
                            ON rpo.article_id = cflw.article_id
                              AND rpo.site_local_id = cflw.site_local_id
                              AND rpo.key_week > cflw.last_week_of_promo_campaign
                GROUP BY cflw.article_id,
                         cflw.campaign_synthetic_key,
                         cflw.site_local_id
                ),

  -- Step 12 C: pinpoints the exact first and last day of the extension window
  -- Explanation on naming: for the join we use the format --> dmd_<start/end>_<ext/waste>_<type of waste> for join, and window_<start/end>_<ext/waste>_<type of waste> for naming the columns
  -- extension: refers to a promo extension window
  -- regular: refers to products from regular assortment except bbd products
  -- bbd: refers to products from regular assortment with bbd
  -- in/out: refers to products not from regular assortment, these go in for promo and out after
  campaign_extension_clearing_waste_window_dates AS (
                SELECT
                  cow.article_id,
                  cow.campaign_synthetic_key,
                  cow.site_local_id,                                                                     -- per-site windows
                  -- supplier‐funded promo window
                  cow.first_week_of_promo_campaign,
                  cow.last_week_of_promo_campaign,
                  -- SPACE windows:
                  -- 3 window dates exist for 2 different windows. In which the window_transition_space is the end date of the first window and the begin date of the second window.
                  dmd_first_week_promo_campaign.week_start_date - 14   AS window_start_space,            -- begin date of first window space cost KPI
                  dmd_last_week_promo_campaign.week_start_date + 6     AS window_transition_space,       -- end_date of first window, start date of second window space cost KPI
                  dmd_end_of_space_window.week_start_date              AS window_end_space,              -- end date of second window space cost KPI
                  -- EXTENSION windows:
                  dmd_start_extension.week_start_date + 7              AS window_start_extension,        -- +7 to have the window start on the monday after the last promo week
                  dmd_end_extension.week_start_date                    AS window_end_extension,
                  -- Extension fallback windows (4-weeks of regular sales if expected_base_sales_qty is zero)
                  (dmd_first_week_promo_campaign.week_start_date - 30) AS window_start_regular_fallback, -- -30 to have 4 full weeks before the promo starts
                  (dmd_first_week_promo_campaign.week_start_date - 2)  AS window_end_regular_fallback,   -- -2 because the promo is communicated on sunday, day before the promo starts, which has influence on the regular sales on sunday.
                  -- WASTE windows:
                  dmd_start_waste_reg_in_out.week_start_date + 7       AS window_start_waste_regular_in_out,
                  dmd_start_waste_bbd.week_start_date                  AS window_start_waste_bbd,
                  dmd_end_waste_in_out.week_start_date                 AS window_end_waste_in_out,
                  dmd_end_waste_regular_bbd.promo_week_start_date      AS window_end_waste_regular_bbd
                FROM extension_and_clearing_cutoff_week AS cow
                  INNER JOIN dim.dm_date AS dmd_end_waste_regular_bbd
                             ON cow.next_regular_po_inbound_date = dmd_end_waste_regular_bbd.key_date
                  -- Window boundaries for Space Costs KPI:
                  INNER JOIN dim.dm_week AS dmd_first_week_promo_campaign
                             ON cow.first_week_of_promo_campaign = dmd_first_week_promo_campaign.key_week
                  INNER JOIN dim.dm_week AS dmd_last_week_promo_campaign
                             ON cow.last_week_of_promo_campaign = dmd_last_week_promo_campaign.key_week
                  INNER JOIN dim.dm_week AS dmd_end_of_space_window
                             ON cow.in_out_waste_cut_off_week = dmd_end_of_space_window.key_week
                  -- Following 5 Inner Joins link each cut_off week to a unique dm_week table, as in the select statement their corresponding searched date (using dm_date table) is different.
                  INNER JOIN dim.dm_week AS dmd_end_extension
                             ON cow.extension_and_clearing_cutoff_week = dmd_end_extension.key_week
                  INNER JOIN dim.dm_week AS dmd_start_extension
                             ON cow.last_week_of_promo_campaign = dmd_start_extension.key_week
                  INNER JOIN dim.dm_week AS dmd_start_waste_reg_in_out
                             ON cow.last_week_of_promo_campaign = dmd_start_waste_reg_in_out.key_week
                  INNER JOIN dim.dm_week AS dmd_end_waste_in_out
                             ON cow.in_out_waste_cut_off_week = dmd_end_waste_in_out.key_week
                  INNER JOIN dim.dm_week AS dmd_start_waste_bbd
                             ON cow.first_week_of_promo_campaign = dmd_start_waste_bbd.key_week
                ),

  -- Step 12 D.1: For every prp_promotion_id we need to identify the anchor week of the promo extension, this is the first week of the promo extension
  prp_anchor_week AS (
                SELECT
                  pta.prp_promotion_id,
                  MIN(dw.key_week)        AS promo_key_week,
                  MIN(dw.week_start_date) AS promo_week_start_date
                FROM promotion_type_article_level pta
                  JOIN dim.dm_promotion dp
                       ON dp.promotion_id = pta.prp_promotion_id
                  JOIN dim.dm_date d
                       ON d.date BETWEEN dp.promo_activation_date AND dp.promo_termination_date
                  JOIN dim.dm_week dw
                       ON dw.key_week = d.key_week
                WHERE pta.promotion_type = 'Extended' -- fallback is only needed for extended promos, clearing promos have no regular sales
                GROUP BY pta.prp_promotion_id
                ),

  -- Step 12 D.2: Calculating the expected sales if promo extension did not take place using the base_cu algorithm to calculate this.
  promo_extension_base_sales_qty_estimate AS (
                SELECT
                  badr.article_id      AS article_id,
                  badr.site_id         AS site_id,
                  pta.prp_promotion_id AS prp_promotion_id,
                  SUM(badr.base_cu)    AS expected_base_sales_qty -- estimate of regular sales of product if it wasn't in a promo extended campaign
                FROM temp.inbound_historical_delivery_date_base_adr AS badr
                  INNER JOIN promotion_type_article_level AS pta
                             ON pta.article_id = badr.article_id
                               AND pta.promotion_type = 'Extended'
                  INNER JOIN dim.dm_promotion AS dp
                             ON dp.promotion_id = pta.prp_promotion_id
                WHERE aggregation_level = 'day-fc'
                  -- badr.delivery_date - 1 --> because promos are keyed by order date, while badr is keyed by delivery date.
                  -- At Picnic most orders are delivered the next day. The promo window (dp.promo_activation_date … dp.promo_termination_date) reflects when the price/promo is shown in the app (order day)
                  AND badr.delivery_date - 1 BETWEEN dp.promo_activation_date AND dp.promo_termination_date
                GROUP BY badr.article_id, badr.site_id, pta.prp_promotion_id
                ),

  -- Step 12 D.3: Calculating the average regular sales in the 4 weeks before the promo started, this is used as fallback if expected_base_sales_qty is zero
  regular_sales_fallback_4w_prp AS (
                SELECT
                  pta.prp_promotion_id,
                  dma.article_id,
                  ds.site_local_id,
                  SUM(fto.post_del_regular_qty)       AS total_regular_qty_4w,
                  SUM(fto.post_del_regular_qty) / 4.0 AS avg_weekly_regular_qty_4w
                FROM promotion_type_article_level AS pta
                  INNER JOIN prp_anchor_week AS paw
                             ON paw.prp_promotion_id = pta.prp_promotion_id
                  INNER JOIN dim.dm_article AS dma
                             ON dma.article_id = pta.article_id
                  INNER JOIN dim.ft_orderline AS fto
                             ON fto.key_article = dma.key_article
                  INNER JOIN dim.dm_site AS ds
                             ON ds.key_site = fto.key_fc AND ds.site_type = 'FC'
                  INNER JOIN dim.dm_order AS o
                             ON o.key_order = fto.key_order AND o.order_actual = 'yes'
                  INNER JOIN dim.dm_customer AS c
                             ON c.key_customer = fto.key_customer AND c.cust_internal = 'no'
                  INNER JOIN dim.dm_date AS dd
                             ON dd.key_date = fto.key_delivery_date
                WHERE pta.promotion_type = 'Extended' -- No clearing, as clearing promo has no regular sales
                  AND dd.date BETWEEN (paw.promo_week_start_date - 56) AND (paw.promo_week_start_date - 28)
                  AND fto.post_del_regular_qty > 0
                GROUP BY pta.prp_promotion_id, dma.article_id, ds.site_local_id
                ),

  -- Step 12 E: Calculating the KPIs needed to calculate the costs of the (first part of the) promo extension cost: 'The extended promo's' and the second part: 'The clearing promo's'.
  -- This CTE shows the extended cost per prp_promotion_id, article_id, site_id (a prp_promotion_id is unique per week of extension)
  promo_extension_and_clearing_cost AS (
                SELECT
                  pebsqe.prp_promotion_id,
                  dma.article_id,
                  df.fc_local_id                                AS site_id,
                  ANY_VALUE(
                    dp.promo_activation_date)                   AS promo_extension_start_date,
                  SUM(
                    fto.post_del_promo_qty)                     AS promo_sales_qty,
                  -- we need to make sure that the expected_base_sales_qty is equal or smaller than promo sales qty, if base.cu is zero we take AVG of last 4 weeks regular sales as fallback
                  -- as we could make a mistake in estimating the base_sales_qty, so new is --> _expected_base_sales_qty, which is the better version of expected_base_sales_qty
                  AVG(rsf.avg_weekly_regular_qty_4w)            AS avg_weekly_regular_qty_4w,
                  LEAST(ANY_VALUE(IFF(pebsqe.expected_base_sales_qty < 1.5, rsf.avg_weekly_regular_qty_4w,
                                      pebsqe.expected_base_sales_qty)),
                        SUM(fto.post_del_promo_qty))            AS _expected_base_sales_qty,
                  ANY_VALUE(
                    pebsqe.expected_base_sales_qty)             AS expected_base_sales_qty,         -- for sanity check
                  SUM(
                    fto.post_del_net_sales_promo_amount)        AS promo_post_del_net_sales_eur,
                  SUM(
                    fto.net1_amount)                            AS purchase_price,
                  promo_post_del_net_sales_eur - purchase_price AS front_margin_promo_eur,          --> absolute value, promotion, article, site
                  front_margin_promo_eur + SUM(
                    fto.post_del_discount_amount)               AS front_margin_regular_eur,
                  front_margin_promo_eur /
                  promo_sales_qty                               AS promo_front_margin_per_item_eur,
                  front_margin_regular_eur /
                  promo_sales_qty                               AS regular_front_margin_per_item_eur,
                  IFF(
                    ANY_VALUE(
                      pta.promotion_type) = 'Extended',
                    --  margin that we would have gained if we would have not done the extension campaign
                    (
                      _expected_base_sales_qty *
                      regular_front_margin_per_item_eur)
                      --  margin gained from doing the promo extension
                      - (
                      promo_sales_qty *
                      promo_front_margin_per_item_eur),
                    0)                                          AS extended_promo_cost_per_prp_week,
                  -- Clearing as it is given below is always profit (- cost) as we compare it with a sale that would not have happened otherwise.
                  -- It is good to understand that the effect of cannibalisation is not taken into account here.
                  IFF(
                    ANY_VALUE(
                      pta.promotion_type) = 'Clearing', (
                      -(
                        promo_sales_qty * promo_front_margin_per_item_eur)),
                    0)                                          AS clearing_promo_cost_per_prp_week --> is the same as -(front_margin_promo_eur)
                FROM dim.ft_orderline AS fto
                  INNER JOIN dim.dm_article AS dma
                             ON dma.key_article = fto.key_article
                  INNER JOIN dim.dm_date AS dd
                             ON dd.key_date = fto.key_order_date
                  INNER JOIN dim.dm_promotion AS dp
                             ON dp.key_promotion = fto.key_promotion
                  INNER JOIN dim.dm_fc AS df
                             ON df.key_fc = fto.key_fc
                  -- Take only orderlines that are linked to 'Extended' or 'Clearing' promo
                  INNER JOIN promotion_type_article_level AS pta
                             ON pta.prp_promotion_id = dp.promotion_id
                               AND pta.article_id = dma.article_id
                  LEFT JOIN promo_extension_base_sales_qty_estimate AS pebsqe
                            ON pebsqe.prp_promotion_id = dp.promotion_id
                              AND pebsqe.article_id = dma.article_id
                              AND pebsqe.site_id = df.fc_local_id
                  LEFT JOIN regular_sales_fallback_4w_prp AS rsf
                            ON rsf.prp_promotion_id = dp.promotion_id
                              AND rsf.article_id = dma.article_id
                              AND rsf.site_local_id = df.fc_local_id
                WHERE fto.post_del_promo_qty > 0
                  AND dd.date BETWEEN dp.promo_activation_date AND dp.promo_termination_date
                  AND pta.promotion_type IN ('Extended', 'Clearing')
                GROUP BY pebsqe.prp_promotion_id, df.fc_local_id, dma.article_id
                ),

  -- Step 12 F: Summing the prp_promotion weeks to get the total campaign costs.
  kpi_extended_clearing_cost AS (
                SELECT
                  cod.campaign_synthetic_key,
                  cod.article_id,
                  cod.site_local_id,
                  SUM(
                    peck.extended_promo_cost_per_prp_week) AS extended_promo_cost_per_campaign,
                  SUM(
                    peck.clearing_promo_cost_per_prp_week) AS clearing_promo_cost_per_campaign,
                  -- After a promo extended promo takes place until the buffer stock is below 30 days of stock (based on expected sales qty).
                  -- So all sales during this extension have a shares of cost which is: total extended cost / total sales during extension (same goes for clearing)
                  SUM(
                    peck.promo_sales_qty)                  AS total_promo_extension_and_clearing_sales_qty
                FROM campaign_extension_clearing_waste_window_dates AS cod
                  -- Extended promo and clearing promo has the same window as waste, the in/out ends quicker as most of the times it's maximum a week of clearing.
                  -- However there are exceptions, and by following the extended promo window these exceptions are captured.
                  -- This longer window for clearing can't bother the outcome as it always concerns in/out products and so these products won't be sold regularly.
                  LEFT JOIN promo_extension_and_clearing_cost AS peck
                            ON peck.article_id = cod.article_id
                              AND peck.site_id = cod.site_local_id
                              AND
                               peck.promo_extension_start_date BETWEEN cod.window_start_extension AND cod.window_end_extension
                GROUP BY cod.article_id, cod.campaign_synthetic_key, cod.site_local_id
                ),

  -- Step 13: Calculation of the Waste cost KPI
  -- Step 13 A: pull every single “promo‐rootcause” waste event
  article_waste_cost_per_date AS (
                SELECT
                  article_id,
                  site_id,
                  date AS date, -- date when waste was recorded
                  cogs AS waste_cogs_eur
                FROM edge.inbound_rootcauses_waste_dashboard
                WHERE LOWER(first_split) = 'expired'
                  AND LOWER(second_split) IN ('overforecasted', 'unknown')
                  -- include both “with Promo” and “without Promo”
                  AND TRIM(third_split) ILIKE ANY ('Promo', '')
                ),

  -- 13 B: for BBD‐tracked articles compute their shelf life in days
  article_minimum_shelf_life AS (
                SELECT
                  dma.article_id,
                  (
                    dma.art_freshness_guarantee_supplier_day_count
                      - dma.art_freshness_guarantee_store_day_count) AS minimum_shelf_life_days
                FROM dim.dm_article AS dma
                WHERE dma.art_freshness_guarantee_supplier_day_count IS NOT NULL
                ),

  -- 13 C: compute In/Out, Regular, and BBD waste in one pass
  kpi_waste_cost AS (
                SELECT
                  cod.campaign_synthetic_key,
                  cod.article_id,
                  cod.site_local_id,
                  -- 3 Waste types: In/Out, BBD, Regular
                  CASE
                    WHEN ANY_VALUE(
                           pac.assortment_continuity) = 'In/Out'
                      THEN SUM(
                      wc_in_out.waste_cogs_eur)
                    WHEN ANY_VALUE(
                           amsl.article_id) IS NOT NULL
                      AND ANY_VALUE(
                            dma.art_wms_registration) ILIKE '%BBD%'
                      THEN SUM(
                      wc_bbd.waste_cogs_eur)
                    ELSE SUM(
                      wc_regular.waste_cogs_eur)
                  END AS waste_cost_eur
                FROM campaign_extension_clearing_waste_window_dates AS cod
                  LEFT JOIN product_assortment_continuity AS pac
                            ON pac.article_id = cod.article_id
                  LEFT JOIN article_minimum_shelf_life AS amsl
                            ON amsl.article_id = cod.article_id
                  LEFT JOIN dim.dm_article AS dma
                            ON dma.article_id = cod.article_id
                  -- In/Out Waste
                  LEFT JOIN article_waste_cost_per_date AS wc_in_out
                            ON wc_in_out.article_id = cod.article_id
                              AND wc_in_out.site_id = cod.site_local_id
                              AND
                               (wc_in_out.date BETWEEN cod.window_start_waste_regular_in_out AND cod.window_end_waste_in_out)
                  -- Regular Waste
                  LEFT JOIN article_waste_cost_per_date AS wc_regular
                            ON wc_regular.article_id = cod.article_id
                              AND wc_regular.site_id = cod.site_local_id
                              AND
                               (wc_regular.date BETWEEN cod.window_start_waste_regular_in_out AND cod.window_end_waste_regular_bbd)
                  -- BBD Waste
                  LEFT JOIN article_waste_cost_per_date AS wc_bbd
                            ON wc_bbd.article_id = cod.article_id
                              AND wc_bbd.site_id = cod.site_local_id
                              AND
                               (wc_bbd.date BETWEEN cod.window_start_waste_bbd AND cod.window_end_waste_regular_bbd)
                GROUP BY cod.campaign_synthetic_key, cod.article_id, site_local_id
                ),

  -- Step 14: Calculation of the Handling KPI
  -- Step 14 A:Extract all warehouse movement events relevant to handling. It filters for specific event types (PUT_AWAY, REPLENISH_STOCK, RECEIVE, MOVE_STOCK),
  -- ensures events are successful, and classifies each into a move_type (e.g. TO_OVERFLOW, TO_BUFFER_MOVE, etc.).
  replenish_data_events AS (
                SELECT
                  dhu_target.hu_subtype                                  AS target_hu_subtype,
                  EQUAL_NULL(dhu_source.hu_subtype, 'BUFFER_LOCATION')   AS is_from_buffer_move,
                  EQUAL_NULL(dhu_target.hu_subtype, 'BUFFER_LOCATION')   AS is_to_buffer_move,
                  -- CONTAINS(target_hu_subtype, 'PICK_LOCATION')           AS is_target_pick,
                  CONTAINS(target_hu_subtype, 'PICK_LOCATION') AND
                  NOT IFNULL(CONTAINS(sap.event_detail, 'Buffer'), FALSE)
                    AND NOT IFNULL(CONTAINS(source_hu_id, 'BUF'), FALSE) AS is_regular_replenishment,
                  target_hu_id ILIKE '%OF%'                              AS is_to_overflow,
                  CASE
                    WHEN is_to_overflow                                THEN 'TO_OVERFLOW'
                    WHEN is_from_buffer_move AND NOT is_to_buffer_move THEN 'FROM_BUFFER_MOVE'
                    WHEN NOT is_from_buffer_move AND is_to_buffer_move THEN 'TO_BUFFER_MOVE'
                    WHEN is_from_buffer_move AND is_to_buffer_move     THEN 'BUFFER_TO_BUFFER_MOVE'
                    WHEN is_regular_replenishment                      THEN 'REGULAR_REPLENISHMENT'
                  END                                                    AS move_type,
                  fwe.key_article,
                  fwe.cu_qty,
                  sap.task_seconds
                FROM dim.ft_wms_events AS fwe --Use for location data
                  LEFT JOIN picnic_global_prod.mrt.sc_activity_productivity AS sap --Use for productivity data
                            ON
                              STARTSWITH(sap.site_global_id, UPPER(public.f_get_market())) -- filter to only current market
                                AND
                              sap.event_activity = fwe.event_type -- prefilter for smaller subset
                                AND sap.event_id = fwe.event_id
                  INNER JOIN dim.dm_handling_unit AS dhu_source
                             ON fwe.key_source_handling_unit = dhu_source.key_handling_unit
                  INNER JOIN dim.dm_handling_unit AS dhu_target
                             ON fwe.key_target_handling_unit = dhu_target.key_handling_unit
                WHERE (sap.event_activity IS NULL OR
                       sap.event_activity IN ('PUT_AWAY', 'REPLENISH_STOCK', 'RECEIVE', 'MOVE_STOCK'))
                  AND fwe.event_type IN
                      ('PUT_AWAY', 'REPLENISH_STOCK', 'RECEIVE',
                       'MOVE_STOCK') -- do twice for smaller join
                  AND fwe.key_source_handling_unit != fwe.key_target_handling_unit
                  AND fwe.status = 'SUCCESS'
                  AND fwe.key_date >
                      public.f_get_key_date(DATEADD(MONTH, -12, CURRENT_DATE()), 'Europe/Amsterdam')
                  AND (sap.activity_date IS NULL OR
                       sap.activity_date > DATEADD(MONTH, -12, CURRENT_DATE()))
                  AND move_type IS NOT NULL
                ),

  -- 14 B: Aggregated handling seconds per CU over past 12 months
  handling_seconds_per_cu AS (
                SELECT
                  ((SUM(IFF(move_type = 'TO_OVERFLOW', task_seconds, 0)) /
                    NULLIFZERO(SUM(IFF(move_type = 'TO_OVERFLOW', cu_qty, 0))))
                    + (SUM(IFF(move_type = 'TO_BUFFER_MOVE', task_seconds, 0)) /
                       NULLIFZERO(SUM(IFF(move_type = 'TO_BUFFER_MOVE', cu_qty, 0))))
                    + (SUM(IFF(move_type = 'FROM_BUFFER_MOVE', task_seconds, 0)) /
                       NULLIFZERO(SUM(IFF(move_type = 'FROM_BUFFER_MOVE', cu_qty, 0))))
                    ) AS total_seconds_of_handling_per_cu
                FROM replenish_data_events
                WHERE move_type IN ('TO_OVERFLOW', 'TO_BUFFER_MOVE', 'FROM_BUFFER_MOVE')
                ),

  -- 14 C: Add the transport component and compute the final handling cost in euros.
  transport_time_cu AS (
                SELECT
                  dma.article_id,
                  -- Handling time per CU (from previous CTE calc)
                  ANY_VALUE(hcu.total_seconds_of_handling_per_cu) AS total_seconds_of_handling_per_cu,
                  -- Transport time per CU:  120 sec * (CU/RC + CU/(RC/3)) = 120 * 4 * CU/RC ; RC = 8.323e8 mm3
                  ANY_VALUE((pa.transport_time_repl_buffer_and_back) * (
                    ((dma.art_volume_mm3) / (pa.volume_rc * 1e9))
                      + ((dma.art_volume_mm3) / ((pa.fill_rate_rc_buffer_to_repl) * (pa.volume_rc * 1e9)))
                    ))                                            AS total_seconds_of_transport_per_cu,
                  -- Handling cost in €: 40€ / 3600 sec = 0,011€/sec (salary shopper)
                  ANY_VALUE(
                    ((hcu.total_seconds_of_handling_per_cu) + ((pa.transport_time_repl_buffer_and_back) * (
                      ((dma.art_volume_mm3) / (pa.volume_rc * 1e9))
                        + ((dma.art_volume_mm3) / ((pa.fill_rate_rc_buffer_to_repl) * (pa.volume_rc * 1e9)))))) *
                    ((pa.salary_cost_shopper) / 3600.0))          AS handling_cost_eur_per_cu
                FROM dim.dm_article AS dma
                  CROSS JOIN handling_seconds_per_cu AS hcu
                  CROSS JOIN parameters AS pa
                GROUP BY dma.article_id
                ),

  -- 14 D: Create table showing the count of stock in the BUFFER zone of the FC
  buffer_stock_daily AS (
                SELECT
                  dmd.date            AS stock_date,
                  ds.site_local_id,
                  dma.article_id,
                  SUM(ft_wlad.cu_qty) AS buffer_cu_qty
                FROM dim.ft_warehouse_location_article_daily AS ft_wlad
                  INNER JOIN dim.dm_handling_unit_location AS dm_hul
                             ON ft_wlad.key_handling_unit_location = dm_hul.key_handling_unit_location
                  INNER JOIN dim.dm_site AS ds
                             ON ft_wlad.key_site = ds.key_site
                  INNER JOIN dim.dm_date AS dmd
                             ON ft_wlad.key_date = dmd.key_date
                  INNER JOIN dim.dm_article AS dma
                             ON ft_wlad.key_article = dma.key_article
                -- Line below illustrates the buffer location
                WHERE dm_hul.location_hu_type LIKE '%AREA%' AND dm_hul.location_handling_unit_id NOT LIKE '%NPL%'
                GROUP BY dmd.date, ds.site_local_id, dma.article_id
                ),

  -- 14 E: Identifying the buffer stock on the first day AFTER Supplier-Funded promo (buffer_before_after_promo) and after determining the handling cost kpi
  kpi_handling_cost AS (
                SELECT
                  cflw.campaign_synthetic_key,
                  cflw.article_id,
                  cflw.site_local_id,
                  bsd_after.buffer_cu_qty                       AS buffer_cu_after,
                  bsd_before.buffer_cu_qty                      AS buffer_cu_before,
                  GREATEST(
                    COALESCE(bsd_after.buffer_cu_qty, 0) - COALESCE(bsd_before.buffer_cu_qty, 0),
                    0
                  )                                             AS overstock_cu_day_1,
                  overstock_cu_day_1
                    * COALESCE(ttc.handling_cost_eur_per_cu, 0) AS handling_cost_eur_per_campaign
                FROM campaign_first_and_last_week AS cflw
                  INNER JOIN dim.dm_week AS dmw_first_week
                             ON dmw_first_week.key_week = cflw.first_week_of_promo_campaign
                  INNER JOIN dim.dm_week AS dmw_last_week
                             ON dmw_last_week.key_week = cflw.last_week_of_promo_campaign
                  -- Chosen for left join, so also the campaigns with no buffer stock on those days are included
                  LEFT JOIN buffer_stock_daily AS bsd_before
                            ON bsd_before.article_id = cflw.article_id
                              AND bsd_before.site_local_id = cflw.site_local_id
                              AND bsd_before.stock_date =
                                  dmw_first_week.week_start_date - 14 -- 2 weeks before the first day of SF promo
                  LEFT JOIN buffer_stock_daily AS bsd_after
                            ON bsd_after.article_id = cflw.article_id
                              AND bsd_after.site_local_id = bsd_before.site_local_id
                              AND bsd_after.stock_date =
                                  dmw_last_week.week_start_date + 7 -- first day after SF promo
                  LEFT JOIN transport_time_cu AS ttc
                            ON ttc.article_id = cflw.article_id
                ),

  -- Step 15: Calculation of the Space cost KPI
  -- 15 A: Pre-SF look-back: count days with any buffer (>0) 14 days before and up to the last SF-promo day,
  --      then multiply by initial overstock (at day +1 after SF) by 24 h.
  buffer_time_hours_during_promo AS (
                SELECT
                  cod.campaign_synthetic_key,
                  cod.article_id,
                  cod.site_local_id,
                  cod.window_start_space,
                  cod.window_transition_space,
                  -- number of days with any buffer presence in the first window for space
                  COUNT_IF(COALESCE(bsd.buffer_cu_qty, 0) > 0)  AS number_of_days_with_buffer_until_end_of_promo,
                  -- initial overstock on day +1 after SF
                  ANY_VALUE(hc.overstock_cu_day_1)              AS overstock_cu_day_1,
                  ANY_VALUE(hc.overstock_cu_day_1) *
                  number_of_days_with_buffer_until_end_of_promo AS total_buffer_time_days_during -- Absolute value of the days of overstock taken place during the promotion.
                FROM campaign_extension_clearing_waste_window_dates AS cod
                  -- baseline before/after buffer levels
                  LEFT JOIN kpi_handling_cost AS hc
                            ON hc.campaign_synthetic_key = cod.campaign_synthetic_key
                              AND hc.article_id = cod.article_id
                              AND hc.site_local_id = cod.site_local_id
                  -- daily buffer stock count
                  LEFT JOIN buffer_stock_daily AS bsd
                            ON bsd.article_id = cod.article_id
                              AND bsd.site_local_id = cod.site_local_id
                              AND bsd.stock_date BETWEEN cod.window_start_space AND cod.window_transition_space
                GROUP BY cod.campaign_synthetic_key,
                         cod.article_id,
                         cod.site_local_id,
                         cod.window_start_space,
                         cod.window_transition_space
                ),

  -- 15 B.1: Daily overstock present in buffer after SF promo, per campaign/site
  post_promo_daily_buffer_overstock AS (
                SELECT
                  cod.campaign_synthetic_key,
                  cod.article_id,
                  cod.site_local_id,
                  dd.date                                                       AS stock_date,
                  cod.window_transition_space + 1                               AS window_transition_space, -- first day after SF promo
                  LEAST(
                    COALESCE(cod.window_end_space, DATE '9999-12-31'),
                    DATEADD(DAY, 365, cod.window_transition_space + 1)
                  )                                                             AS window_end_space_365_promo,
                  -- daily buffer snapshot (0 if missing)
                  COALESCE(bsd.buffer_cu_qty, 0)                                AS buffer_cu_qty_day,
                  -- overstock actually occupying buffer on this day, capped by initial overstock and baseline
                  GREATEST(COALESCE(bsd.buffer_cu_qty, 0) - COALESCE(hc.buffer_cu_before, 0),
                           0)                                                   AS daily_buffer_overstock_cu,
                  -- If first day after SF promo, then count half day (12h); otherwise full day (24h)
                  IFF(bsd.stock_date = cod.window_transition_space + 1, 12, 24) AS hours_weight_per_day
                FROM campaign_extension_clearing_waste_window_dates AS cod
                  -- baseline before/after buffer levels
                  LEFT JOIN kpi_handling_cost AS hc
                            ON hc.campaign_synthetic_key = cod.campaign_synthetic_key
                              AND hc.article_id = cod.article_id
                              AND hc.site_local_id = cod.site_local_id
                  INNER JOIN dim.dm_date AS dd
                             ON dd.date BETWEEN cod.window_transition_space + 1
                               AND LEAST(
                                 COALESCE(cod.window_end_space, DATE '9999-12-31'), -- next SF promo week start (Mon)
                                 DATEADD(DAY, 365, cod.window_transition_space + 1))
                  -- daily buffer stock snapshot
                  LEFT JOIN buffer_stock_daily AS bsd
                            ON bsd.article_id = cod.article_id
                              AND bsd.site_local_id = cod.site_local_id
                              AND bsd.stock_date = dd.date  -- hard 1-year cap starting at transition day (first day after SF promo)
                ),

  -- 15 B.2: The effective end date is the final date until which overstock is counted for space cost after a certain campaign/site
  post_effective_end_date AS (
                SELECT
                  ppdbo.campaign_synthetic_key,
                  ppdbo.article_id,
                  ppdbo.site_local_id,
                  ppdbo.stock_date,
                  -- Choose first day when stock = 0, or end of 365-day cap, or next-SF promo - whichever is earlier
                  MIN(
                    IFF(
                      COALESCE(
                        daily_buffer_overstock_cu, 0) = 0, ppdbo.stock_date, ppdbo.window_end_space_365_promo)) OVER (
                      PARTITION BY ppdbo.campaign_synthetic_key, ppdbo.article_id, ppdbo.site_local_id) AS effective_window_end_space_date
                FROM post_promo_daily_buffer_overstock AS ppdbo
                ),

  -- 15 B.3: keep only daily rows strictly before the effective end date (no zero-absorbing window fn)
  buffer_time_hours_after_promo AS (
                SELECT
                  ppdbo.campaign_synthetic_key,
                  ppdbo.article_id,
                  ppdbo.site_local_id,
                  MAX(pee.effective_window_end_space_date - ppdbo.window_transition_space) AS days_of_stock_after_promo,
                  SUM(
                    ppdbo.daily_buffer_overstock_cu * ppdbo.hours_weight_per_day)          AS total_buffer_time_hours_after,
                  total_buffer_time_hours_after / 24.0                                     AS total_buffer_time_days_after
                FROM post_promo_daily_buffer_overstock AS ppdbo
                  INNER JOIN post_effective_end_date AS pee
                             ON pee.campaign_synthetic_key = ppdbo.campaign_synthetic_key
                               AND pee.article_id = ppdbo.article_id
                               AND pee.site_local_id = ppdbo.site_local_id
                               AND pee.stock_date = ppdbo.stock_date
                WHERE ppdbo.stock_date BETWEEN ppdbo.window_transition_space AND pee.effective_window_end_space_date
                GROUP BY ppdbo.campaign_synthetic_key, ppdbo.article_id, ppdbo.site_local_id
                ),

  -- 15 C: Space Cost (€) = TBT * volume(m³/CU) * storage_rate
  kpi_space_cost AS (
                SELECT
                  hc.campaign_synthetic_key,
                  hc.article_id,
                  hc.site_local_id,
                  bth_after.days_of_stock_after_promo                               AS days_of_stock_after_promo,
                  -- NEW
                  COALESCE(bth_after.total_buffer_time_days_after, 0)               AS total_buffer_time_days_after,
                  COALESCE(bth_during.total_buffer_time_days_during, 0)             AS total_buffer_time_days_during,
                  -- convert mm^3 → m^3
                  (dma.art_volume_mm3 / 1e9)                                        AS article_volume_m3_per_cu,
                  -- storage rate € / m^3 / hour (given)
                  pa.storage_cost_eur_m3_hour                                       AS storage_cost_eur_per_m3_hour,
                  -- cost per article per day
                  ((dma.art_volume_mm3 / 1e9) * pa.storage_cost_eur_m3_hour * 24.0) AS space_cost_eur_per_cu_day,
                  -- final KPI (NEW: making sure if there's no overstock, no cost are calculated)
                  ROUND(
                    IFF(
                      COALESCE(bth_during.total_buffer_time_days_during, 0) = 0,
                      0,
                      ((COALESCE(bth_after.total_buffer_time_days_after, 0)
                        + COALESCE(bth_during.total_buffer_time_days_during, 0)) * 24)
                        * (dma.art_volume_mm3 / 1e9) * pa.storage_cost_eur_m3_hour
                    ), 2)                                                           AS space_cost_eur_per_campaign
                FROM kpi_handling_cost AS hc -- key driver (includes all campaigns/sites)
                  LEFT JOIN buffer_time_hours_after_promo AS bth_after
                            ON bth_after.campaign_synthetic_key = hc.campaign_synthetic_key
                              AND bth_after.article_id = hc.article_id
                              AND bth_after.site_local_id = hc.site_local_id
                  LEFT JOIN buffer_time_hours_during_promo AS bth_during
                            ON bth_during.campaign_synthetic_key = hc.campaign_synthetic_key
                              AND bth_during.article_id = hc.article_id
                              AND bth_during.site_local_id = hc.site_local_id
                  INNER JOIN dim.dm_article AS dma
                             ON hc.article_id = dma.article_id
                  CROSS JOIN parameters AS pa
                ),

  -- 16 A: COGS per CU (eur) — avg of the 10 most recent rows with value > 0.01
  cogs_of_last_14_orderlines AS (
                SELECT
                  dma.article_id,
                  fto.net1_unit_amount
                FROM dim.ft_orderline AS fto
                  INNER JOIN dim.dm_article AS dma
                             ON dma.key_article = fto.key_article
                WHERE fto.net1_unit_amount > 0.01  -- ignore NULL/0/very small values
                  AND fto.net1_unit_amount < 45.00 -- bottle of whisky is most expensive product, so all above is wrong
                QUALIFY ROW_NUMBER() OVER (PARTITION BY dma.article_id
                  ORDER BY fto.key_order_date DESC -- Sort rows for each article from newest to oldest.
                  ) <= 14 -- take 14 most recent valid rows
                ),

  ranking_last_ten_orderlines AS (
                SELECT
                  clo.article_id,
                  clo.net1_unit_amount,
                  ROW_NUMBER() OVER (PARTITION BY article_id ORDER BY net1_unit_amount ASC)  AS r_asc,
                  ROW_NUMBER() OVER (PARTITION BY article_id ORDER BY net1_unit_amount DESC) AS r_desc
                FROM cogs_of_last_14_orderlines AS clo
                ),

  -- exclude the 2 highest and 2 lowest values to avoid outliers
  avarage_cogs_per_cu AS (
                SELECT
                  article_id,
                  AVG(net1_unit_amount) AS cogs_eur_per_cu
                FROM ranking_last_ten_orderlines
                WHERE r_asc > 2 AND r_desc > 2 -- drop the single min and max
                GROUP BY article_id
                ),

  -- Step 16 B: MERT calculation --> MERT per article (days): (COGS (per article) - C_handling (per article)) / C_space_per_article_day
  kpi_mert AS (
                SELECT
                  dma.article_id,
                  -- components
                  COALESCE(
                    avg_cogs.cogs_eur_per_cu, 0)                                             AS cogs_eur_per_cu,
                  COALESCE(
                    ttc.handling_cost_eur_per_cu,
                    0)                                                                       AS handling_cost_eur_per_cu,
                  (dma.art_volume_mm3 / 1e9)                                                 AS article_volume_m3_per_cu,
                  pa.storage_cost_eur_m3_hour                                                AS storage_cost_eur_m3_hour,
                  -- daily space cost per CU
                  ((article_volume_m3_per_cu) * pa.storage_cost_eur_m3_hour * 24.0)          AS space_cost_eur_per_cu_day,
                  -- MERT (days)
                  (cogs_eur_per_cu - handling_cost_eur_per_cu) / (space_cost_eur_per_cu_day) AS mert_days_per_cu
                FROM dim.dm_article AS dma
                  LEFT JOIN transport_time_cu AS ttc
                            ON ttc.article_id = dma.article_id
                  LEFT JOIN avarage_cogs_per_cu AS avg_cogs
                            ON avg_cogs.article_id = dma.article_id
                  CROSS JOIN parameters AS pa
                )

SELECT
  cflw.article_id,
  ANY_VALUE(cflw.first_week_of_promo_campaign)                     AS key_week,
  cflw.campaign_synthetic_key                                      AS campaign_id,
  IFF(GROUPING(cflw.site_local_id) = 1, 'ALL', cflw.site_local_id) AS site_id,
  ANY_VALUE(dma.art_brand_name)                                    AS brand_name,
  ANY_VALUE(dma.art_supply_chain_name)                             AS article_name,
  ANY_VALUE(dma.art_temperature_zone)                              AS temperature_zone,
  MAX(dma.art_freshness_guarantee_supplier_day_count -
      dma.art_freshness_guarantee_store_day_count)                 AS best_before_date,
  ANY_VALUE(pp4wa.mover_category)                                  AS mover_category,
  ANY_VALUE(pac.assortment_continuity)                             AS assortment_continuity,
  COALESCE(ROUND(SUM(lmc.campaign_art_lost_margin_eur), 2), 0)     AS campaign_article_lost_margin_eur,             --> absolute lost margin in the promo week
  COALESCE(ROUND(AVG(lmc.campaign_art_promo_gross_margin_per_item_eur), 2),
           0)                                                      AS campaign_art_promo_gross_margin_per_item_eur, --> this is just the margin per item in the promo week
  COALESCE(ROUND(AVG(lmc.campaign_art_lost_margin_per_item_eur), 2),
           0)                                                      AS lost_margin_cost_per_cu_eur,                  --> lost margin per item in the promo week, based on unavailable qty (so no unavailable means 0cts per item)
  COALESCE(ROUND(SUM(lmc.campaign_unavailable_qty), 2), 0)         AS campaign_unavailable_qty,                     
  COALESCE(ROUND(SUM(lmc.campaign_art_promo_sales_qty), 2), 0)     AS campaign_promo_sales_qty,                     
  COALESCE(ROUND(SUM(lmc.campaign_art_promo_gross_margin_eur), 2),
           0)                                                      AS campaign_promo_gross_margin_eur,              
  COALESCE(SUM(hc.overstock_cu_day_1), 0)                          AS overstock_cu_day_1,
  COALESCE(ROUND(SUM(ecc.extended_promo_cost_per_campaign), 2), 0) AS campaign_extended_promo_cost_eur,
  COALESCE(ROUND(DIV0NULL((SUM(ecc.extended_promo_cost_per_campaign)), (SUM(hc.overstock_cu_day_1))),
                 2),
           0)                                                      AS extended_promo_cost_per_cu_eur,
  COALESCE(ROUND(SUM(ecc.clearing_promo_cost_per_campaign), 2), 0) AS campaign_clearing_promo_cost_eur,
  COALESCE(ROUND(DIV0NULL((SUM(ecc.clearing_promo_cost_per_campaign)), (SUM(hc.overstock_cu_day_1))),
                 2),
           0)                                                      AS clearing_promo_cost_per_cu_eur,
  COALESCE(ROUND(SUM(wc.waste_cost_eur), 2), 0)                    AS campaign_waste_cost_eur,

  COALESCE(ROUND(DIV0NULL((SUM(wc.waste_cost_eur)), (SUM(hc.overstock_cu_day_1))), 2),
           0)                                                      AS waste_cost_eur_per_cu_eur,                    --> Divided by overstock at day +1 after SF promo

  COALESCE(ROUND(SUM(hc.handling_cost_eur_per_campaign), 2), 0)    AS campaign_handling_cost_eur,
  COALESCE(ROUND(DIV0NULL((SUM(hc.handling_cost_eur_per_campaign)), (SUM(hc.overstock_cu_day_1))), 2),
           0)                                                      AS handling_cost_eur_per_cu_eur,                 --> Divided by overstock at day +1 after SF promo
  COALESCE(ROUND(SUM(sc.space_cost_eur_per_campaign), 2), 0)       AS campaign_space_cost_eur,
  COALESCE(ROUND(DIV0NULL((SUM(sc.space_cost_eur_per_campaign)), (SUM(hc.overstock_cu_day_1))), 2),
           0)                                                      AS space_cost_eur_per_cu_eur,                    --> Divided by overstock at day +1 after SF promo
  ROUND(AVG(mert.mert_days_per_cu), 2)                             AS mert_days_per_cu,
  -- Reputational Damage
  COALESCE(SUM(lmc.reputational_cost_of_unavailibility_eur),
           0)                                                      AS reputational_cost_of_unavailibility_eur,
  -- -- Total costs
  ROUND(campaign_article_lost_margin_eur + campaign_extended_promo_cost_eur + campaign_clearing_promo_cost_eur
          + campaign_waste_cost_eur + campaign_handling_cost_eur +
        campaign_space_cost_eur, 2)                                AS total_cost_campaign_eur,
  -- Over- and under-forecasted cost per item
  ROUND((extended_promo_cost_per_cu_eur + clearing_promo_cost_per_cu_eur
    + waste_cost_eur_per_cu_eur + handling_cost_eur_per_cu_eur +
         space_cost_eur_per_cu_eur),
        2)                                                         AS total_cost_over_forecast_per_item_eur,
  ROUND(lost_margin_cost_per_cu_eur, 2)                            AS total_cost_under_forecast_per_item_eur
FROM campaign_first_and_last_week AS cflw
  INNER JOIN dim.dm_article AS dma
             ON dma.article_id = cflw.article_id
  LEFT JOIN promo_period_4weeks_ago AS pp4wa
            ON pp4wa.article_id = cflw.article_id
              AND pp4wa.promo_start_week = cflw.first_week_of_promo_campaign
  LEFT JOIN product_assortment_continuity AS pac
            ON pac.article_id = cflw.article_id
  LEFT JOIN kpi_lost_margin_cost AS lmc
            ON lmc.article_id = cflw.article_id
              AND lmc.campaign_synthetic_key = cflw.campaign_synthetic_key
              AND lmc.site_local_id = cflw.site_local_id
  LEFT JOIN kpi_extended_clearing_cost AS ecc
            ON ecc.article_id = cflw.article_id
              AND ecc.campaign_synthetic_key = cflw.campaign_synthetic_key
              AND ecc.site_local_id = cflw.site_local_id
  LEFT JOIN kpi_waste_cost AS wc
            ON wc.article_id = cflw.article_id
              AND wc.campaign_synthetic_key = cflw.campaign_synthetic_key
              AND wc.site_local_id = cflw.site_local_id
  LEFT JOIN transport_time_cu AS ttc
            ON ttc.article_id = cflw.article_id
  LEFT JOIN kpi_handling_cost AS hc
            ON hc.article_id = cflw.article_id
              AND hc.campaign_synthetic_key = cflw.campaign_synthetic_key
              AND hc.site_local_id = cflw.site_local_id
  LEFT JOIN kpi_space_cost AS sc
            ON sc.campaign_synthetic_key = cflw.campaign_synthetic_key
              AND sc.article_id = cflw.article_id
              AND sc.site_local_id = cflw.site_local_id
  LEFT JOIN kpi_mert AS mert
            ON mert.article_id = cflw.article_id
WHERE cflw.first_week_of_promo_campaign >= public.f_get_key_week(DATEADD(MONTH, -12, CURRENT_DATE), 'UTC')
GROUP BY
  GROUPING SETS ( (cflw.article_id, cflw.campaign_synthetic_key),
                  (cflw.article_id, cflw.campaign_synthetic_key, cflw.site_local_id) );




