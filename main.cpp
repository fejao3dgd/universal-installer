#include <iostream>
#include <string>
#include <cstdio>

using namespace std;

int main() {
    string base_dis;
	string universal =
    	"\033[92m" R"(
                                        ####
        ##        ##    ####       ##   ####    ##          ##  #########   ###########       ######         #########      ###
        ##        ##    ##  ##     ##            ##        ##   ##          ##         ##   ##      ##      ###     ###     ###
        ##        ##    ##   ##    ##   ####     ##        ##   ##          ##         ##    ##     ##      ##       ##     ###
        ##        ##    ##    ##   ##   ####     ##        ##   #######     ###########       ###           ##       ##     ###
        ##        ##    ##     ##  ##   ####      ##      ##    ##          ##  ###         #   ###         ###########     ###
         ##########     ##      ## ##   ####       ########     ##          ##    ###       ##    ###       ###     ###     ###
          ########      ##       ####   ####        ######      #########   ##      ###       #####         ##       ##     ############


        ####
        ####	####       ##     ######    #################       #########      ###              ###             #########   ########### 
                ##  ##     ##   ##      ##       ######            ###     ###     ###              ###             ##          ##         ## 
        ####	##   ##    ##    ##      #        ####             ##       ##     ###              ###             ##          ##         ##  
        ####	##    ##   ##     ###             ####             ##       ##     ###              ###             #######     ########### 
        ####	##     ##  ##   #   ###           ####             ###########     ###              ###             ##          ##  ###    
        ####	##      ## ##   ##    ###         ####             ###     ###     ###              ###             ##          ##    ###   
        ####	##	 ####     #####           ####             ##       ##     ############     ############    #########   ##      ### 
    )";

    FILE* distro = popen("grep  '^ID_LIKE=' /etc/os-release | cut -d '=' -f2 | tr -d '\"'", "r");


    cout << universal << "\033[0m" << endl;

    char base[128];
    while (fgets(base, sizeof(base), distro) != nullptr) {
        base_dis += base;
    }
    pclose(distro);

    if (base_dis.empty()) {
        distro = popen("grep '^ID=' /etc/os-release | cut -d '=' -f2 | tr -d '\"' ", "r");
        while (fgets(base, sizeof(base), distro) != nullptr) {
            base_dis += base;
            
        }
        pclose(distro);
    }
    
    if (!base_dis.empty() && base_dis.back() == '\n') {
        base_dis.pop_back();
    }

    if (base_dis.empty()) {
        base_dis = "\033[31m""ERRO! Nenhuma distro base achada";
    }
    cout << "\033[96m""Distro base achada: " << base_dis << "\033[0m" << endl;

    return 0;
};
