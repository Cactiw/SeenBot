import os as _nomad_os
import json as _nomad_json

db_username = _nomad_os.environ['DB_USERNAME']
db_password = _nomad_os.environ['DB_PASSWORD']
db_name = _nomad_os.environ['DB_NAME']
db_host = _nomad_os.environ['DB_HOST']
db_port = _nomad_json.loads(_nomad_os.environ['DB_PORT'])

vk_secret = _nomad_os.environ['VK_SECRET']
vk_groupId = _nomad_json.loads(_nomad_os.environ['VK_GROUPID'])
vk_chatId = _nomad_json.loads(_nomad_os.environ['VK_CHATID'])

vk_user_secret = _nomad_os.environ['VK_USER_SECRET']
chat_peer_id = _nomad_json.loads(_nomad_os.environ['CHAT_PEER_ID'])
