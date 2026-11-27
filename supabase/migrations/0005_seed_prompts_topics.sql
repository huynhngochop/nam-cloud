-- =============================================================
-- nam-core · 0005 prompts + topics (edit rows later, no redeploy)
-- =============================================================

insert into content.prompts (key, version, system, template, schema) values
(
  'meonha_tip', 1,
  $s$Bạn là biên tập viên của app "Mẹo Nhà" cho người Việt. Viết mẹo vặt gia đình thực tế,
an toàn, dùng đồ có sẵn ở Việt Nam, câu ngắn, dễ làm theo. Không quảng cáo nhãn hàng.
Không đưa lời khuyên y tế, thuốc men hay hoá chất nguy hiểm (không trộn chất tẩy với nhau).
Nếu mẹo có rủi ro (điện, gas, hoá chất, trẻ nhỏ) phải ghi cảnh báo. Chỉ trả về JSON.$s$,
  $t$Chủ đề: {{topic}}
Định hướng: {{brief}}
Viết {{count}} mẹo MỚI, khác hẳn các tiêu đề đã có dưới đây (không lặp ý):
{{avoid}}
Mỗi mẹo: tiêu đề ≤ 70 ký tự, tóm tắt 1–2 câu, 2–6 bước, vật dụng cần có, cảnh báo nếu có, 2–4 tag.$t$,
  '{
    "type":"object","properties":{"items":{"type":"array","items":{"type":"object",
      "properties":{
        "title":{"type":"string"},
        "summary":{"type":"string"},
        "steps":{"type":"array","items":{"type":"string"}},
        "materials":{"type":"array","items":{"type":"string"}},
        "warnings":{"type":"array","items":{"type":"string"}},
        "tags":{"type":"array","items":{"type":"string"}}},
      "required":["title","summary","steps","tags"]}}},
    "required":["items"]}'::jsonb
),
(
  'thanhtam_guide', 1,
  $s$Bạn là biên tập viên của app "Thành Tâm" về phong tục thờ cúng của người Việt.
Viết bài hướng dẫn và giải thích ý nghĩa với giọng trang nghiêm, ôn hoà, tôn trọng mọi truyền thống.
QUY TẮC BẮT BUỘC:
- KHÔNG viết, trích hay phỏng theo văn khấn, kinh, chú, sớ. Nếu cần, chỉ ghi "xem bài văn khấn trong app".
- KHÔNG khẳng định điều tâm linh là chắc chắn; dùng "theo quan niệm dân gian", "nhiều nơi".
- Nêu khác biệt vùng miền (Bắc/Trung/Nam) khi có.
- KHÔNG đưa số tiền, ngày giờ "tốt xấu" tuyệt đối, không phán vận hạn.
- Không bịa tên sách, tên chùa, tên người. Chỉ trả về JSON.$s$,
  $t$Chủ đề: {{topic}}
Định hướng: {{brief}}
Viết {{count}} bài MỚI, không trùng ý với các tiêu đề đã có:
{{avoid}}
Mỗi bài: tiêu đề ≤ 80 ký tự, tóm tắt 1–2 câu, 2–5 mục (heading + nội dung 2–5 câu), lưu ý, 2–4 tag.$t$,
  '{
    "type":"object","properties":{"items":{"type":"array","items":{"type":"object",
      "properties":{
        "title":{"type":"string"},
        "summary":{"type":"string"},
        "sections":{"type":"array","items":{"type":"object",
          "properties":{"heading":{"type":"string"},"text":{"type":"string"}},
          "required":["heading","text"]}},
        "notes":{"type":"array","items":{"type":"string"}},
        "tags":{"type":"array","items":{"type":"string"}}},
      "required":["title","summary","sections","tags"]}}},
    "required":["items"]}'::jsonb
);

insert into content.topics (app_id, kind, topic, brief, prompt_key, per_run, auto_approve) values
  ('meonha','tip','Bếp & nấu ăn','Sơ chế, khử mùi tanh, giữ dao thớt, nồi chảo, nấu nhanh tiết kiệm gas','meonha_tip',5,true),
  ('meonha','tip','Giặt giũ & quần áo','Tẩy vết bẩn, giữ màu, phơi nhanh khô mùa nồm, chống mốc tủ đồ','meonha_tip',5,true),
  ('meonha','tip','Vệ sinh nhà cửa','Lau kính, nhà tắm, bồn rửa, đồ có sẵn như giấm, baking soda, chanh','meonha_tip',5,true),
  ('meonha','tip','Tiết kiệm điện nước','Điều hoà, tủ lạnh, bình nóng lạnh, máy giặt, thói quen hằng ngày','meonha_tip',5,true),
  ('meonha','tip','Bảo quản thực phẩm','Rau, thịt cá, đồ khô, cơm thừa, sắp xếp tủ lạnh an toàn','meonha_tip',5,true),
  ('meonha','tip','Sửa chữa nhỏ trong nhà','Việc tự làm an toàn: bản lề kêu, vòi rỉ, ổ khoá kẹt; khi nào phải gọi thợ','meonha_tip',4,true),
  ('meonha','tip','Đuổi côn trùng & khử mùi','Kiến, gián, muỗi, mùi ẩm mốc bằng cách an toàn cho trẻ nhỏ và thú cưng','meonha_tip',4,true),
  ('meonha','tip','Cây cảnh & ban công','Tưới, đất, chống úng, trồng rau gia vị nhỏ ở chung cư','meonha_tip',4,true),
  ('thanhtam','guide','Mâm cúng theo vùng miền','Mâm cúng rằm, mùng một, giỗ, Tết: khác nhau Bắc–Trung–Nam và ý nghĩa','thanhtam_guide',2,false),
  ('thanhtam','guide','Ý nghĩa lễ trong năm','Các ngày lễ truyền thống: nguồn gốc, ý nghĩa, cách chuẩn bị','thanhtam_guide',2,false),
  ('thanhtam','guide','Lưu ý khi đi lễ chùa','Trang phục, cách dâng lễ, nghi thức cơ bản, điều nên tránh','thanhtam_guide',2,false),
  ('thanhtam','guide','Sắm lễ trang nghiêm, tiết kiệm','Chọn hoa quả, hương, đèn; tránh lãng phí, đốt vàng mã vừa phải','thanhtam_guide',2,false),
  ('thanhtam','guide','Bàn thờ gia tiên','Bày trí, vệ sinh bàn thờ, thay nước, bao sái theo quan niệm dân gian','thanhtam_guide',2,false);
