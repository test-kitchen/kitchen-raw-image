apt_update 'noble package lists'
haproxy_install 'package'
haproxy_config_defaults 'defaults' do
  mode 'tcp'
  option []
end
haproxy_listen 'kitchen-smoke' do
  bind '127.0.0.1:18443'
  mode 'tcp'
  server ['local 127.0.0.1:18080']
end
execute 'enable HAProxy in the image' do
  command 'systemctl --root=/ enable haproxy.service'
end
