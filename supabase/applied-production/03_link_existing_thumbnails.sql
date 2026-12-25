BEGIN;

-- Sets thumbnail_path on the 79 existing designs. No other column is assigned
-- (the existing trigger refreshes updated_at). All 79 or none.
CREATE TEMP TABLE thumb_links (id UUID, image_path TEXT, thumbnail_path TEXT, bytes BIGINT) ON COMMIT DROP;
INSERT INTO thumb_links VALUES
  ('9110b8b1-7542-414d-a099-2a1f9d3decf0', 'choli/0136f0d9-759a-43a9-a34c-0c01d07a838c.webp', 'thumbnails/choli/0136f0d9-759a-43a9-a34c-0c01d07a838c_thumb.webp', 30988),
  ('c8e2b35a-7111-4387-ae63-41c90893b6f7', 'choli/02ad8fe5-34c4-47c9-a608-5f0ca61a9b7c.webp', 'thumbnails/choli/02ad8fe5-34c4-47c9-a608-5f0ca61a9b7c_thumb.webp', 31256),
  ('dced9e9f-21be-4557-9c00-ed999bbf3259', 'choli/09a58197-07de-4dd2-8073-81c3caec594f.webp', 'thumbnails/choli/09a58197-07de-4dd2-8073-81c3caec594f_thumb.webp', 23998),
  ('77012d20-19d6-45e6-ac77-f40f71907604', 'choli/09ac34cd-4d0b-44c6-9582-4ce21af6a80a.webp', 'thumbnails/choli/09ac34cd-4d0b-44c6-9582-4ce21af6a80a_thumb.webp', 48916),
  ('aeca080b-c04e-47ca-8118-dee6f184308e', 'choli/0e6c4a2a-f9f2-41c4-8900-35966e7b4e1e.webp', 'thumbnails/choli/0e6c4a2a-f9f2-41c4-8900-35966e7b4e1e_thumb.webp', 35444),
  ('6e08572e-77f5-4375-a50a-24f5670b388a', 'choli/11827356-83dd-4051-b2fa-baa1d2ef0798.webp', 'thumbnails/choli/11827356-83dd-4051-b2fa-baa1d2ef0798_thumb.webp', 31054),
  ('3da335db-6ad1-4397-8eae-3ad1ecf4a13a', 'choli/11ffb232-1091-48b1-b1cc-94b6d24b153e.webp', 'thumbnails/choli/11ffb232-1091-48b1-b1cc-94b6d24b153e_thumb.webp', 32672),
  ('34af86ea-c0d2-4e32-8af6-30343bde12ab', 'choli/14a61687-9ba5-4bed-870d-7a7229d17aca.webp', 'thumbnails/choli/14a61687-9ba5-4bed-870d-7a7229d17aca_thumb.webp', 26652),
  ('8cb7effa-361a-41db-afb7-24dbb89c5e10', 'choli/1cbeb2ca-184c-4eff-8ed9-4da54a060764.webp', 'thumbnails/choli/1cbeb2ca-184c-4eff-8ed9-4da54a060764_thumb.webp', 38320),
  ('cd484efe-7cce-4362-a2b1-535f126582a2', 'choli/1ce2a9c5-b18f-45e1-93be-717ee86412c0.webp', 'thumbnails/choli/1ce2a9c5-b18f-45e1-93be-717ee86412c0_thumb.webp', 31402),
  ('9fdc3587-41ab-4273-a124-da80f4d5da6e', 'choli/1fbbdf77-ddd2-4e5e-9706-d3ebfa3648ac.webp', 'thumbnails/choli/1fbbdf77-ddd2-4e5e-9706-d3ebfa3648ac_thumb.webp', 32442),
  ('831e27a9-dd95-42e7-a423-ecb91e0275f7', 'choli/244e596b-d21a-4ae2-b66f-3c2e2f159e23.webp', 'thumbnails/choli/244e596b-d21a-4ae2-b66f-3c2e2f159e23_thumb.webp', 43252),
  ('5506028a-def7-4d6c-b913-6850d96b381b', 'choli/3408c1a7-c59b-4d96-aa34-45d392133d4c.webp', 'thumbnails/choli/3408c1a7-c59b-4d96-aa34-45d392133d4c_thumb.webp', 31616),
  ('7225dd16-78e7-4c81-a8fe-e604d4f78f37', 'choli/3dcfc7a1-9315-453d-bb40-edc6a299d506.webp', 'thumbnails/choli/3dcfc7a1-9315-453d-bb40-edc6a299d506_thumb.webp', 61184),
  ('f4a3cf30-52d8-405d-9561-f6a6e1d866ed', 'choli/3ee59521-86bb-4977-bb97-4b3329372cf2.webp', 'thumbnails/choli/3ee59521-86bb-4977-bb97-4b3329372cf2_thumb.webp', 48978),
  ('457928c9-3a62-4c36-97fb-ae4a2c26bfbc', 'choli/4438c599-df46-4bba-befb-726c36396e70.webp', 'thumbnails/choli/4438c599-df46-4bba-befb-726c36396e70_thumb.webp', 47076),
  ('4a36bbe3-0674-4ccf-bed3-e4a45b05c903', 'choli/463b4489-881e-4d32-9c39-48319145d192.webp', 'thumbnails/choli/463b4489-881e-4d32-9c39-48319145d192_thumb.webp', 66338),
  ('a218e696-cbbf-4808-adcd-383b8ac1e513', 'choli/4899aacd-f06a-402a-adbe-95b6bfdab2d9.webp', 'thumbnails/choli/4899aacd-f06a-402a-adbe-95b6bfdab2d9_thumb.webp', 28246),
  ('dffdd1ee-a1e6-437c-b1d5-57c7dbb38f66', 'choli/591ad7c1-81be-447b-8301-a8360ad19213.webp', 'thumbnails/choli/591ad7c1-81be-447b-8301-a8360ad19213_thumb.webp', 41548),
  ('0916e6d4-e13d-492b-8131-25cd58daeb70', 'choli/5d4b522e-64db-4c04-a69a-aee4b2447423.webp', 'thumbnails/choli/5d4b522e-64db-4c04-a69a-aee4b2447423_thumb.webp', 23324),
  ('7caf77c9-6cc9-494a-a8f9-a421aae4be16', 'choli/6e9e9ae7-87e8-46a1-9d8a-27072a362ce9.webp', 'thumbnails/choli/6e9e9ae7-87e8-46a1-9d8a-27072a362ce9_thumb.webp', 30866),
  ('2d290816-065c-4927-8f4b-a38dedd877e1', 'choli/74f00790-5d60-471d-b497-c6a310f4f98e.webp', 'thumbnails/choli/74f00790-5d60-471d-b497-c6a310f4f98e_thumb.webp', 29442),
  ('86f38ca2-038f-4a9a-8d33-99fb820467e4', 'choli/75607811-9a86-4f34-923f-14e6d979b245.webp', 'thumbnails/choli/75607811-9a86-4f34-923f-14e6d979b245_thumb.webp', 22378),
  ('c7d15b43-211b-48c3-a4ea-dae95fd4e793', 'choli/797d5e98-cdaf-47da-83e8-bd2c0718ce61.webp', 'thumbnails/choli/797d5e98-cdaf-47da-83e8-bd2c0718ce61_thumb.webp', 36262),
  ('004a3916-f274-46f1-ad62-ac6b946ea0ce', 'choli/7d8406aa-e706-4aeb-b02b-25bee14447fd.webp', 'thumbnails/choli/7d8406aa-e706-4aeb-b02b-25bee14447fd_thumb.webp', 27762),
  ('94d9dd85-be5b-4e67-93c1-96550c8d5803', 'choli/80c33e44-0ff1-4cfb-a38d-7164b59c2568.webp', 'thumbnails/choli/80c33e44-0ff1-4cfb-a38d-7164b59c2568_thumb.webp', 20142),
  ('81b8d22d-597c-448d-91ed-832849d40999', 'choli/853536f6-8f68-40ea-aa3c-490c685e82e2.webp', 'thumbnails/choli/853536f6-8f68-40ea-aa3c-490c685e82e2_thumb.webp', 24504),
  ('59204169-4adf-4c27-af8e-1cb2e2e3355a', 'choli/8b41c883-661a-4144-b193-99bff02c5572.webp', 'thumbnails/choli/8b41c883-661a-4144-b193-99bff02c5572_thumb.webp', 33976),
  ('187ca11a-d225-4464-9d8c-0e0674ab568a', 'choli/932b604a-007b-4284-ba6e-0ec1e424f9d4.webp', 'thumbnails/choli/932b604a-007b-4284-ba6e-0ec1e424f9d4_thumb.webp', 30994),
  ('891a0c2b-467e-4ed3-93f4-fb4c2c035ab7', 'choli/96ddf511-0991-463c-a633-f7413578e98e.webp', 'thumbnails/choli/96ddf511-0991-463c-a633-f7413578e98e_thumb.webp', 42794),
  ('3df9541b-8f49-4213-92db-72d4ac546ea2', 'choli/9ad3c782-506d-4908-a0fc-37982103b981.webp', 'thumbnails/choli/9ad3c782-506d-4908-a0fc-37982103b981_thumb.webp', 38488),
  ('8f7cdf1f-272f-4e89-a292-306237bdfa3b', 'choli/9c195a96-0be4-4523-a1e3-63ce015de1a7.webp', 'thumbnails/choli/9c195a96-0be4-4523-a1e3-63ce015de1a7_thumb.webp', 32288),
  ('693cf9f7-a4a1-48e4-8569-f0852046a2c7', 'choli/9c99f378-9c64-4b85-b028-7a5090e08212.webp', 'thumbnails/choli/9c99f378-9c64-4b85-b028-7a5090e08212_thumb.webp', 52048),
  ('0d21ba78-71d8-4906-9555-66ab120305a1', 'choli/a0abb52b-7867-47a4-a453-a25574529fa6.webp', 'thumbnails/choli/a0abb52b-7867-47a4-a453-a25574529fa6_thumb.webp', 27154),
  ('06062d88-cfcf-4c6c-b558-ca5f1498f7ad', 'choli/ab2c384a-fb42-45e8-b812-a0e91ab9272a.webp', 'thumbnails/choli/ab2c384a-fb42-45e8-b812-a0e91ab9272a_thumb.webp', 35606),
  ('4e588bd8-cfee-4834-8fdc-2a61b52a5536', 'choli/ac2b929f-8651-4eb5-a8eb-76111085d603.webp', 'thumbnails/choli/ac2b929f-8651-4eb5-a8eb-76111085d603_thumb.webp', 43252),
  ('8e705abb-61f7-45a1-b812-7f146f400c5d', 'choli/addbb0de-b9c4-4171-b586-22d6bcb2fd3a.webp', 'thumbnails/choli/addbb0de-b9c4-4171-b586-22d6bcb2fd3a_thumb.webp', 37494),
  ('d376e060-5455-4dc2-960d-29bef7bff5b3', 'choli/ae7c0bf4-ff0d-4fd3-b771-f056028b6f28.webp', 'thumbnails/choli/ae7c0bf4-ff0d-4fd3-b771-f056028b6f28_thumb.webp', 22134),
  ('89304c18-8420-4065-a015-0313e6e55be3', 'choli/b2afc75f-9bb8-4f5f-8f8f-a8cbd940f3da.webp', 'thumbnails/choli/b2afc75f-9bb8-4f5f-8f8f-a8cbd940f3da_thumb.webp', 37532),
  ('8d4eb9ba-f349-44c3-865a-e0bc2376147b', 'choli/b518651b-c98b-42de-b911-c62b4328d21a.webp', 'thumbnails/choli/b518651b-c98b-42de-b911-c62b4328d21a_thumb.webp', 49756),
  ('57d6a563-4445-4c09-a0d8-44c03b7d5dc9', 'choli/c092792d-aa08-4f24-9a84-8415db847d0d.webp', 'thumbnails/choli/c092792d-aa08-4f24-9a84-8415db847d0d_thumb.webp', 38650),
  ('f73545d8-18a9-4492-8630-642b34d47272', 'choli/c263fca5-4288-44a2-97de-234f99835620.webp', 'thumbnails/choli/c263fca5-4288-44a2-97de-234f99835620_thumb.webp', 42558),
  ('72373cbb-5c50-46dd-8896-945725f69db9', 'choli/c3843f47-6d3f-43b9-8f48-64d5ed03814b.webp', 'thumbnails/choli/c3843f47-6d3f-43b9-8f48-64d5ed03814b_thumb.webp', 36498),
  ('19988240-b376-4d61-869b-accb29ffa551', 'choli/c7cfdb42-a774-48cb-8722-74b2cb561482.webp', 'thumbnails/choli/c7cfdb42-a774-48cb-8722-74b2cb561482_thumb.webp', 40930),
  ('657694df-2c78-442d-8c1c-72be635765de', 'choli/c83100fa-c1f3-4340-b525-c0307624cb3c.webp', 'thumbnails/choli/c83100fa-c1f3-4340-b525-c0307624cb3c_thumb.webp', 29524),
  ('8abb5189-08ca-4287-bd3e-d50d43048f6e', 'choli/ccd26d8f-04d6-4074-8037-81a0d534f791.webp', 'thumbnails/choli/ccd26d8f-04d6-4074-8037-81a0d534f791_thumb.webp', 33330),
  ('5172580b-fbca-4086-aafb-8f29d1ae9361', 'choli/cef6e168-295d-4820-96c8-13b4189b1e43.webp', 'thumbnails/choli/cef6e168-295d-4820-96c8-13b4189b1e43_thumb.webp', 49610),
  ('2a057192-f456-4fa1-a543-2f686fa2b4b1', 'choli/cff13638-f162-4a11-9419-b8e2bb7c0edb.webp', 'thumbnails/choli/cff13638-f162-4a11-9419-b8e2bb7c0edb_thumb.webp', 44638),
  ('863877a2-efac-466a-82c6-cc29d921e24f', 'choli/d4a9100a-bee1-4b37-a61c-be21b8a0127f.webp', 'thumbnails/choli/d4a9100a-bee1-4b37-a61c-be21b8a0127f_thumb.webp', 28588),
  ('b40c96fc-2434-4d6e-81d4-c1a80ced24b4', 'choli/e4cb56ef-75d9-40bc-8131-2a0ddac69d35.webp', 'thumbnails/choli/e4cb56ef-75d9-40bc-8131-2a0ddac69d35_thumb.webp', 26810),
  ('8a6fdf5f-3add-489e-a9c1-d2f779f35ef0', 'choli/e5f76d7e-220e-40c2-91e9-44b9f0a547fe.webp', 'thumbnails/choli/e5f76d7e-220e-40c2-91e9-44b9f0a547fe_thumb.webp', 25886),
  ('38153385-c71a-47fc-97f6-b6e34525de48', 'choli/ea4a96ef-bfba-43db-acd8-313191203496.webp', 'thumbnails/choli/ea4a96ef-bfba-43db-acd8-313191203496_thumb.webp', 55560),
  ('4b475f15-0c02-4600-97c5-72bcd1908d40', 'choli/eb4814c3-c089-463b-b9b8-b9bf2eeb3611.webp', 'thumbnails/choli/eb4814c3-c089-463b-b9b8-b9bf2eeb3611_thumb.webp', 27814),
  ('e47dfbf9-59ed-440e-b40e-62557162b2b2', 'choli/f0fc259f-0218-4568-95f5-e3b1f81a0d21.webp', 'thumbnails/choli/f0fc259f-0218-4568-95f5-e3b1f81a0d21_thumb.webp', 38224),
  ('e5121d74-3d60-4238-9f56-b70911f0b732', 'choli/f24db4eb-aa1b-4fbc-ba9f-d3b4042cf1de.webp', 'thumbnails/choli/f24db4eb-aa1b-4fbc-ba9f-d3b4042cf1de_thumb.webp', 21926),
  ('aecb135b-86b2-495d-8416-75c53663f8ef', 'choli/fc855452-0fc0-48ae-8bf6-15ded54f5d0f.webp', 'thumbnails/choli/fc855452-0fc0-48ae-8bf6-15ded54f5d0f_thumb.webp', 44268),
  ('6fb4fbfb-ea62-456d-b3b2-8bd687c32648', 'saree/00e82d66-e495-430b-9449-f137dd80c716.webp', 'thumbnails/saree/00e82d66-e495-430b-9449-f137dd80c716_thumb.webp', 25660),
  ('36d42f89-a0bf-46e4-92c0-553d63c5dae7', 'saree/01beb62d-1ecf-4aeb-a4d5-b6c53b791554.webp', 'thumbnails/saree/01beb62d-1ecf-4aeb-a4d5-b6c53b791554_thumb.webp', 26090),
  ('7051d2dd-0ca1-4a38-afac-ece19d2d28b6', 'saree/048842f3-39b8-4c80-b974-442de24bffb8.webp', 'thumbnails/saree/048842f3-39b8-4c80-b974-442de24bffb8_thumb.webp', 24160),
  ('2565175a-0b96-46e8-b675-a52118f90ad6', 'saree/0f7b0287-27f5-4da9-a7e9-eccd4794dfb5.webp', 'thumbnails/saree/0f7b0287-27f5-4da9-a7e9-eccd4794dfb5_thumb.webp', 21494),
  ('9003bca5-df73-4713-89f1-1887a641f48a', 'saree/1aea3b1b-3b5f-4498-b4be-0b2fd6b59479.webp', 'thumbnails/saree/1aea3b1b-3b5f-4498-b4be-0b2fd6b59479_thumb.webp', 28818),
  ('ea11e615-8976-4b54-b06e-9041425d3e9e', 'saree/2975cf20-97b3-40dc-a375-4400665cfbb9.webp', 'thumbnails/saree/2975cf20-97b3-40dc-a375-4400665cfbb9_thumb.webp', 32060),
  ('cfaf54ae-3a41-406b-99f8-226c0f737a73', 'saree/3d1f6963-5753-4429-b623-ce94f4d0ba6d.webp', 'thumbnails/saree/3d1f6963-5753-4429-b623-ce94f4d0ba6d_thumb.webp', 31686),
  ('b73c2eb4-c56d-47be-8fb4-62fdb203c913', 'saree/418cb9ae-854a-4fbb-8c53-ed529cf60e28.webp', 'thumbnails/saree/418cb9ae-854a-4fbb-8c53-ed529cf60e28_thumb.webp', 18794),
  ('2d10a3f3-b900-48f3-ad76-7993ade90289', 'saree/514492f5-8563-4e8e-be21-07e21480671b.webp', 'thumbnails/saree/514492f5-8563-4e8e-be21-07e21480671b_thumb.webp', 31580),
  ('2db51b3c-9dbb-44f3-8e0b-ec3cda462735', 'saree/51f731a7-0fb4-4502-9360-24ea7fb12189.webp', 'thumbnails/saree/51f731a7-0fb4-4502-9360-24ea7fb12189_thumb.webp', 24378),
  ('bd790653-b7e7-4a6f-aa31-d44e765c39f0', 'saree/7c0dc3a2-6f94-45aa-ad27-d2a126ba3dfc.webp', 'thumbnails/saree/7c0dc3a2-6f94-45aa-ad27-d2a126ba3dfc_thumb.webp', 40884),
  ('4a42e049-1f16-4d13-9fc4-821c2ccc8a57', 'saree/7e4dad34-8ced-4672-bbbc-ebdd4f1a5244.webp', 'thumbnails/saree/7e4dad34-8ced-4672-bbbc-ebdd4f1a5244_thumb.webp', 19390),
  ('caff9241-d8f5-461b-b64e-1e31af0607ac', 'saree/82246817-1973-40fa-a9b0-d755b6a8a2ee.webp', 'thumbnails/saree/82246817-1973-40fa-a9b0-d755b6a8a2ee_thumb.webp', 20686),
  ('e48accfb-8938-4f8e-a65a-69053d765914', 'saree/9b27cac4-97ff-4910-a39d-8d392819e93a.webp', 'thumbnails/saree/9b27cac4-97ff-4910-a39d-8d392819e93a_thumb.webp', 13068),
  ('8545fa07-d6d8-4b06-8051-18ff1a069885', 'saree/a5c230a2-00c5-4746-9a8b-729129effa39.webp', 'thumbnails/saree/a5c230a2-00c5-4746-9a8b-729129effa39_thumb.webp', 21610),
  ('de0c8aea-f754-4931-a16d-7dd36a1370d8', 'saree/b422bace-f8a6-4c82-8cce-2a676df2b0c8.webp', 'thumbnails/saree/b422bace-f8a6-4c82-8cce-2a676df2b0c8_thumb.webp', 28414),
  ('be49ab64-057b-4928-9835-9dd2a9014cec', 'saree/b746aeda-8c5c-4b63-85f1-d0f317cbf001.webp', 'thumbnails/saree/b746aeda-8c5c-4b63-85f1-d0f317cbf001_thumb.webp', 15190),
  ('3843ffbd-def0-4f81-bfb2-a5354ecfb34f', 'saree/bfbdd8a7-6a10-4705-9ffa-bdb2f5d7b405.webp', 'thumbnails/saree/bfbdd8a7-6a10-4705-9ffa-bdb2f5d7b405_thumb.webp', 24634),
  ('2372e2a6-ef50-44ff-b71c-b5a5d51b1aaa', 'saree/cb44aae7-caba-4e94-829b-64e3f426e9b4.webp', 'thumbnails/saree/cb44aae7-caba-4e94-829b-64e3f426e9b4_thumb.webp', 32886),
  ('00b4af08-4f15-4649-b17c-ee8d28da8304', 'saree/d14fa770-f3ad-4622-9044-6dab12d3571b.webp', 'thumbnails/saree/d14fa770-f3ad-4622-9044-6dab12d3571b_thumb.webp', 22082),
  ('6cafc0aa-1491-42f6-9c72-af181d76c08d', 'saree/d45df711-eda6-44d6-936f-7264bb4e9983.webp', 'thumbnails/saree/d45df711-eda6-44d6-936f-7264bb4e9983_thumb.webp', 35278),
  ('22033b5f-4396-4382-9400-e88a68141f16', 'saree/e73a37ab-8910-4e49-83bf-3525cdf88af3.webp', 'thumbnails/saree/e73a37ab-8910-4e49-83bf-3525cdf88af3_thumb.webp', 30444),
  ('dc14e4cf-711d-4f7c-b510-c4dc097a1411', 'saree/f619d85c-d6e9-4281-8b6b-44f58cdc174a.webp', 'thumbnails/saree/f619d85c-d6e9-4281-8b6b-44f58cdc174a_thumb.webp', 27320);

DO $$
DECLARE
  v_count INT;
BEGIN
  SELECT count(*) INTO v_count
    FROM thumb_links AS t
    JOIN storage.objects AS o ON o.bucket_id = 'design-images' AND o.name = t.thumbnail_path
                             AND (o.metadata ->> 'size')::BIGINT = t.bytes;
  IF v_count <> 79 THEN
    RAISE EXCEPTION 'Only % of 79 thumbnails are uploaded with the expected size. Nothing was changed.', v_count;
  END IF;

  UPDATE public.design_numbers AS d
     SET thumbnail_path = t.thumbnail_path
    FROM thumb_links AS t
   WHERE d.id = t.id AND d.image_path = t.image_path AND d.thumbnail_path IS NULL;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  IF v_count <> 79 THEN
    RAISE EXCEPTION 'Only % of 79 designs still match. All changes are rolled back.', v_count;
  END IF;
END;
$$;

COMMIT;
