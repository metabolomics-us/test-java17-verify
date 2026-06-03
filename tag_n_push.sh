#!/bin/bash

docker tag eros.fiehnlab.ucdavis.edu/ctsproxy:2.0-SNAPSHOT 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/ctsproxy:2.0-SNAPSHOT
docker tag eros.fiehnlab.ucdavis.edu/ctsproxy:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/ctsproxy:latest
docker tag eros.fiehnlab.ucdavis.edu/splash/web:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/splash/web:latest
docker tag eros.fiehnlab.ucdavis.edu/binbase-binvestigate:wcag 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase-binvestigate:wcag
docker tag b28272473c4f 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/cts:b28272473c4f
docker tag eros.fiehnlab.ucdavis.edu/cts:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/cts:latest
docker tag 4047d3bcbd1e 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/msflo:4047d3bcbd1e
docker tag 03684420464c 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/wcmc-similarity4aws:03684420464c
docker tag 1cc6f6c35215 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-similarity:1cc6f6c35215
docker tag 74a943041b06 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-proxy:74a943041b06
docker tag 25fa5f498bab 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-curation-runner:25fa5f498bab
docker tag 1f367b010f60 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-curation-scheduler:1f367b010f60
docker tag c56bbbba30de 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-download-scheduler:c56bbbba30de
docker tag 107c1c51d313 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-persistence-server:107c1c51d313
docker tag ded8cfca3726 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/exposomedb2:ded8cfca3726
docker tag f12f678da716 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/exposome:f12f678da716
docker tag ceb1538b8002 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/metamapp:ceb1538b8002
docker tag eros.fiehnlab.ucdavis.edu/chemrich:0.1 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/chemrich:0.1
docker tag eros.fiehnlab.ucdavis.edu/chemrich:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/chemrich:latest
docker tag 69aa26dffc54 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/rabbitmq-cluster-swarm:69aa26dffc54
docker tag eros.fiehnlab.ucdavis.edu/classyfire-batch:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/classyfire-batch:latest
docker tag ae6362b0d441 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/metda:ae6362b0d441
docker tag 45f5b4f6dca6 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/wcmc-binview:45f5b4f6dca6
docker tag 90eae9cf9ddc 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/rstats:90eae9cf9ddc
docker tag 3f9ca49fd683 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/wcmc-sync-runner:3f9ca49fd683
docker tag 019f2262afc5 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/plotly-orca:019f2262afc5
docker tag 747e88fcfd7d 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-webhooks-server:747e88fcfd7d
docker tag 7dd626149b17 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-repository:7dd626149b17
docker tag 2f2b422e3984 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-auth-server:2f2b422e3984
docker tag d5a4df82aa74 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-discovery:d5a4df82aa74
docker tag ecbcac95ee52 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/dict-ontology:ecbcac95ee52
docker tag b5f9e4efd098 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase-sync-scheduler:b5f9e4efd098
docker tag eros.fiehnlab.ucdavis.edu/binbase-node-discovery:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase-node-discovery:latest
docker tag 199926a66e98 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/ontology-synchronization:199926a66e98
docker tag f89d1eed419f 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase/minix-site:f89d1eed419f
docker tag 698fd3e2629d 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mida:698fd3e2629d
docker tag 68069070c51f 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/fiehnlab-cdn:68069070c51f
docker tag f7d8348adfc8 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/fiehnlab-spell:f7d8348adfc8
docker tag eros.fiehnlab.ucdavis.edu/server-eureka:latest 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/server-eureka:latest


docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/ctsproxy:2.0-SNAPSHOT
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/ctsproxy:latest
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/splash/web:latest
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase-binvestigate:wcag
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/cts:b28272473c4f
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/cts:latest
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/msflo:4047d3bcbd1e
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/wcmc-similarity4aws:03684420464c
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-similarity:1cc6f6c35215
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-proxy:74a943041b06
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-curation-runner:25fa5f498bab
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-curation-scheduler:1f367b010f60
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-download-scheduler:c56bbbba30de
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-persistence-server:107c1c51d313
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/exposomedb2:ded8cfca3726
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/exposome/:f12f678da716
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/metamapp/:ceb1538b8002
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/chemrich:0.1
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/chemrich:latest
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/rabbitmq-cluster-swarm:69aa26dffc54
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/classyfire-batch:latest
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/metda:ae6362b0d441
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/wcmc-binview:45f5b4f6dca6
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/rstats:90eae9cf9ddc
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/wcmc-sync-runner:3f9ca49fd683
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/plotly-orca:019f2262afc5
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-webhooks-server:747e88fcfd7d
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-repository:7dd626149b17
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-auth-server:2f2b422e3984
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mona-discovery:d5a4df82aa74
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/dict-ontology:ecbcac95ee52
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase-sync-scheduler:b5f9e4efd098
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase-node-discovery:latest
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/ontology-synchronization:199926a66e98
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/binbase/minix-site:f89d1eed419f
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/mida:698fd3e2629d
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/fiehnlab-cdn:68069070c51f
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/fiehnlab-spell:f7d8348adfc8
docker push 702514165722.dkr.ecr.us-west-2.amazonaws.com/swarm/server-eureka:latest
