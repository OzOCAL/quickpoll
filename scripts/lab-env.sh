# À charger dans CHAQUE nouveau terminal : source scripts/lab-env.sh
# - autorise les commentaires « # … » dans les commandes tapées dans zsh
# - définit les raccourcis du lab
[ -n "${ZSH_VERSION:-}" ] && setopt interactivecomments
alias mgr='docker exec swarm-tp-manager-1 docker'
alias votes='curl -s http://127.0.0.1:8080/api/results; echo'
echo "lab prêt : mgr, votes, commentaires # activés"
