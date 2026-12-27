// 家事合作任務板｜連線設定
// 兩個值都留空時，頁面會用「試用模式」：資料只存在這支手機，方便先看畫面和流程。
// 填上 Supabase 的 Project URL 和 publishable（或 anon public）金鑰後，就會變成全家同步。
// 這兩個值本來就是給網頁公開使用的，不是密碼。絕對不要填資料庫密碼或 secret / service_role 金鑰。
window.CHORES_CONFIG = {
  supabaseUrl: "https://ysfvsqssgwcbdttglldr.supabase.co",
  supabaseKey: "sb_publishable_-FU2pZZVBPZlrT8gwsp1tw_qbZM1cLE"
};
