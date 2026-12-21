[Unit]
Description=Power alarm demo - synthetic alarm generator (writes to Cassandra for CDC)
After=cassandra.service network-online.target
Wants=cassandra.service network-online.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=/home/ubuntu/producer
Environment=CASSANDRA_HOSTS=127.0.0.1
Environment=CASSANDRA_KEYSPACE=alarms
ExecStart=/home/ubuntu/venv/bin/python3 -u /home/ubuntu/producer/generate_burst_fast.py --count ${generator_count} --duplicate-rate ${generator_duplicate_rate} --concurrency 200 --loop --interval ${generator_interval_seconds}
Restart=always
RestartSec=5
StandardOutput=append:/home/ubuntu/producer/generator.log
StandardError=append:/home/ubuntu/producer/generator.log

[Install]
WantedBy=multi-user.target
